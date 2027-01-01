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
import ContainerizationExtras
import Foundation
import Testing

@testable import ContainerAPIService

/// Renames of containers that run, in a fake runtime and on a fake network.
struct ContainersServiceRenameRunningTests {
    private typealias Fixture = ContainersServiceFixture

    /// A network that outlives API servers.
    private actor FakeNetwork {
        /// The hostname at each address.
        private(set) var hostnames: [String: String] = [:]
        private var failing: String?

        func attach(_ hostname: String, at address: String) throws -> ContainerResource.Attachment {
            hostnames[address] = hostname
            return .init(
                network: "default", hostname: hostname, ipv4Address: try CIDRv4("\(address)/24"), ipv4Gateway: try IPv4Address("192.168.70.1"),
                ipv6Address: nil, macAddress: nil)
        }

        /// Makes a rename to `hostname` fail after it took effect, as if its answer was lost.
        func fail(_ hostname: String) {
            failing = hostname
        }

        func rename(_ attachment: ContainerResource.Attachment, to options: AttachmentOptions) throws {
            hostnames[attachment.ipv4Address.address.description] = options.hostname
            if options.hostname == failing {
                throw ContainerizationError(.timeout, message: "no answer")
            }
        }
    }

    private struct Host {
        let appRoot: URL
        let runtime = FakeRuntime()
        let network = FakeNetwork()

        func add(_ configuration: ContainerConfiguration) throws {
            try Fixture.createBundle(appRoot: appRoot, directory: configuration.id, configuration: configuration)
        }

        /// Has the VM of `id` attached at `address`, and `id` left running if `isRunning`.
        func attach(_ id: String, at address: String, isRunning: Bool = true) async throws {
            await runtime.attach(id, try await network.attach("\(id).test.", at: address))
            if isRunning {
                await runtime.leaveRunning(id)
            }
        }

        func bundle(_ id: String) -> ContainerResource.Bundle {
            .init(path: appRoot.appendingPathComponent("containers").appendingPathComponent(id))
        }

        /// Starts an API server, after the one before crashed if there was any.
        func boot() async throws -> ContainersService {
            let service = try await Fixture.makeService(
                appRoot: appRoot, runtimeHelpers: runtime.runtimeHelpers, remainingHelpers: await runtime.helpers.sorted())
            await service.setNetworkPluginLookup { _ in "test" }
            await service.setAttachmentRename { [network] in try await network.rename($0, to: $1) }
            return service
        }
    }

    private static func withHost(_ body: @escaping @Sendable (Host) async throws -> Void) async throws {
        try await TemporaryStorage.withTempDir { root in
            let host = Host(appRoot: URL(fileURLWithPath: root.string))
            try await host.runtime.releasingAll { try await body(host) }
        }
    }

    private static func container(_ id: String, in service: ContainersService) async throws -> ContainerSnapshot? {
        try await service.list().first { $0.id == id }
    }

    private static func start(_ id: String, in service: ContainersService) async throws {
        try await service.bootstrap(id: id, stdio: [], dynamicEnv: [:])
        try await service.startProcess(id: id, processID: id)
    }

    @Test(arguments: [RuntimeStatus.running, .paused])
    func keepsRunning(status: RuntimeStatus) async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "web"))
            try await host.attach("web", at: "192.168.70.2")
            await host.runtime.leaveRunning("web", status: status)
            let service = try await host.boot()
            let before = try #require(try await Self.container("web", in: service))

            try await service.rename(id: "web", newId: "api")

            #expect(try await service.list().map(\.id) == ["api"])
            let after = try #require(try await Self.container("api", in: service))
            #expect(after.status == status)
            #expect(after.startedDate == before.startedDate)
            #expect(after.networks.map(\.hostname) == ["api.test."])
            #expect(after.networks.map(\.ipv4Address) == before.networks.map(\.ipv4Address))
            #expect(await host.network.hostnames == ["192.168.70.2": "api.test."])
            #expect(try host.bundle("api").configuration.id == "api")
            #expect(!FileManager.default.fileExists(atPath: host.bundle("web").path.path))
            #expect(await host.runtime.isRunning("web"))
            #expect(await host.runtime.helpers == ["web"])
            await Fixture.expectError(.notFound) { try await service.kill(id: "web", processID: "web", signal: "TERM") }

            // It stops and starts again as any other, and its helper then has its name.
            try await service.stop(id: "api", options: .default)
            #expect(await host.runtime.helpers.isEmpty)
            #expect(host.bundle("api").runtimeRecord == nil)
            try await Self.start("api", in: service)
            #expect(await host.runtime.helpers == ["api"])
            #expect(try await Self.container("api", in: service)?.status == .running)
        }
    }

    @Test
    func processesAreReachedUnderTheirRuntimeID() async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "web"))
            let service = try await host.boot()
            let instance = try await service.bootstrap(id: "web", stdio: [], dynamicEnv: [:])
            await Fixture.expectError(.invalidState) { try await service.rename(id: "web", newId: "api") }
            try await service.startProcess(id: "web", processID: "web", instance: instance)
            try await service.rename(id: "web", newId: "api")
            try host.add(Fixture.configuration(id: "web"))

            // A handle made before the rename still refers to the container, an ID to the one that has it.
            try await service.startProcess(id: "web", processID: "exec", instance: instance)
            try await service.kill(id: "web", processID: "exec", instance: instance, signal: "TERM")
            try await service.kill(id: "api", processID: "exec", signal: "TERM")
            await Fixture.expectError(.notFound) { try await service.kill(id: "web", processID: "exec", signal: "TERM") }
            async let status = service.wait(id: "web", processID: "web", instance: instance)
            try await service.kill(id: "api", processID: "api", signal: "TERM")
            #expect(try await status.exitCode == 0)
            #expect(await host.runtime.signals == [["web", "exec"], ["web", "exec"], ["web", "web"]])
            try await Fixture.eventually("it is stopped") { try await Self.container("api", in: service)?.status == .stopped }
        }
    }

    /// Clients that waited when the API server crashed ask again with the name they know.
    @Test
    func handlesOutliveTheAPIServer() async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "web"))
            var service = try await host.boot()
            let instance = try await service.bootstrap(id: "web", stdio: [], dynamicEnv: [:])
            try await service.startProcess(id: "web", processID: "web")
            try await service.rename(id: "web", newId: "api")

            service = try await host.boot()
            async let status = service.wait(id: "web", processID: "web", instance: instance)
            await host.runtime.exit("web", code: 7)
            #expect(try await status.exitCode == 7)
        }
    }

    /// Not on the container that has the name now.
    @Test
    func handlesFollowARenameAfterARestart() async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "web"))
            try host.add(Fixture.configuration(id: "other"))
            var service = try await host.boot()
            let instance = try await service.bootstrap(id: "web", stdio: [], dynamicEnv: [:])
            try await service.startProcess(id: "web", processID: "web")
            try Fixture.autoRemove(at: host.bundle("web").path)

            service = try await host.boot()
            try await service.rename(id: "web", newId: "api")
            try await service.rename(id: "other", newId: "web")
            try await Self.start("web", in: service)
            try await service.kill(id: "web", processID: "exec", instance: instance, signal: "TERM")
            #expect(await host.runtime.signals == [["web", "exec"]])

            await host.runtime.hold(.deregister("web"))
            await host.runtime.exit("web", code: 7)
            try await Fixture.eventually("exit is handled") { [service] in try await service.list().map(\.id) == ["web"] }
            await host.runtime.release(.deregister("web"))
            try await Fixture.eventually("bundle is gone") { !FileManager.default.fileExists(atPath: host.bundle("api").path.path) }
            #expect(try await service.wait(id: "web", processID: "web", instance: instance).exitCode == 7)
            await Fixture.expectError(.notFound) { try await service.kill(id: "web", processID: "web", instance: instance, signal: "TERM") }
            #expect(try await Self.container("web", in: service)?.status == .running)
        }
    }

    /// A new helper of a network keeps the addresses under the names that the containers have after a rename.
    @Test
    func attachmentsWaitForARename() async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "web"))
            try await host.attach("web", at: "192.168.70.2")
            let service = try await host.boot()
            let network = try #require(try await Self.container("web", in: service)?.networks.first).network
            let (renaming, isRenaming) = AsyncStream<Void>.makeStream()
            let (finish, isFinished) = AsyncStream<Void>.makeStream()
            await service.setAttachmentRename { _, _ in
                isRenaming.finish()
                for await _ in finish {}
            }
            let rename = Task { try await service.rename(id: "web", newId: "api") }
            for await _ in renaming {}
            let attachments = Task { await service.attachments(to: network) }
            try await Task.sleep(for: .milliseconds(100))
            isFinished.finish()
            try await rename.value
            #expect(await attachments.value.map(\.hostname) == ["api.test."])
        }
    }

    @Test
    func oldNameIsFreeWhileItRuns() async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "web"))
            try host.add(Fixture.configuration(id: "other"))
            try await host.attach("web", at: "192.168.70.2")
            var service = try await host.boot()
            try await service.rename(id: "web", newId: "api")
            try await service.rename(id: "other", newId: "web")
            // One that doesn't run doesn't claim the helper that has its name.
            service = try await host.boot()
            #expect(try await Self.container("api", in: service)?.status == .running)
            #expect(try await Self.container("web", in: service)?.status == .stopped)

            try await Self.start("web", in: service)
            let runtimeID = try #require(host.bundle("web").runtimeRecord).runtimeID
            #expect(await host.runtime.helpers == ["web", runtimeID])

            service = try await host.boot()
            for id in ["api", "web"] {
                #expect(try await Self.container(id, in: service)?.status == .running)
            }
            try await service.stop(id: "api", options: .default)
            #expect(try await Self.container("web", in: service)?.status == .running)
            #expect(await host.runtime.helpers == [runtimeID])
            try await service.delete(id: "web", force: true)
            #expect(await host.runtime.helpers.isEmpty)
        }
    }

    /// A helper that stays registered may still run the VM from the bundle, also if it told how the container ended.
    @Test(arguments: [nil, 7] as [Int64?], [false, true])
    func leftoverHelperIsRemovedBeforeTheNextStart(exitCode: Int64?, autoRemove: Bool) async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "api"))
            if autoRemove {
                try Fixture.autoRemove(at: host.bundle("api").path)
            }
            try host.bundle("api").setRuntimeRecord(.init(runtimeID: "web", instance: UUID(), isRenamed: true))
            await host.runtime.leaveHelper("web", exitCode: exitCode ?? -1)
            await host.runtime.fail(.deregister("web"))
            let service = try await host.boot()
            #expect(try await Self.container("api", in: service)?.status == .stopped)
            #expect(host.bundle("api").runtimeRecord?.runtimeID == "web")
            if let exitCode {
                #expect(try await service.wait(id: "api", processID: "api").exitCode == Int32(exitCode))
            }

            // No second VM starts on its disk.
            await host.runtime.fail(.deregister("web"))
            await Fixture.expectError(.internalError) { try await service.bootstrap(id: "api", stdio: [], dynamicEnv: [:]) }
            #expect(await host.runtime.helpers == ["web"])
            #expect(host.bundle("api").runtimeRecord?.runtimeID == "web")

            try await Self.start("api", in: service)
            #expect(await host.runtime.helpers == ["api"])
        }
    }

    @Test
    func helperLeftByAFailedStartIsRemovedBeforeTheNext() async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "web"))
            let service = try await host.boot()
            await host.runtime.fail(.bootstrap("web"))
            await host.runtime.fail(.deregister("web"))
            await Fixture.expectError(.internalError) { try await service.bootstrap(id: "web", stdio: [], dynamicEnv: [:]) }
            #expect(await host.runtime.helpers == ["web"])
            #expect(host.bundle("web").runtimeRecord?.runtimeID == "web")
            try await service.rename(id: "web", newId: "api")
            try await Self.start("api", in: service)
            #expect(await host.runtime.helpers == ["api"])
        }
    }

    /// The pod and its guest count as stopped, but its VM may still run.
    @Test
    func podWhoseHelperIsLeftDoesNotStart() async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "pod"))
            try host.add(Fixture.guestConfiguration(id: "guest", pod: "pod"))
            await host.runtime.leaveHelper("pod")
            await host.runtime.fail(.deregister("pod"))
            let service = try await host.boot()
            await host.runtime.fail(.deregister("pod"))
            await Fixture.expectError(.internalError) { try await service.bootstrap(id: "pod", stdio: [], dynamicEnv: [:]) }
            #expect(host.bundle("pod").runtimeRecord?.runtimeID == "pod")
            #expect(await host.runtime.helpers == ["pod"])
            for id in ["pod", "guest"] {
                try await Self.start(id, in: service)
            }
            #expect(await host.runtime.helpers == ["pod"])
        }
    }

    /// A container may get the ID of one of its processes as its name.
    @Test(arguments: [false, true])
    func processWithTheNewNameIsNotTheInitProcess(isGuest: Bool) async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "pod"))
            try host.add(isGuest ? Fixture.guestConfiguration(id: "web", pod: "pod") : Fixture.configuration(id: "web"))
            let service = try await host.boot()
            try await Self.start("pod", in: service)
            let instance = try await service.bootstrap(id: "web", stdio: [], dynamicEnv: [:])
            try await service.startProcess(id: "web", processID: "web", instance: instance)
            try await service.rename(id: "web", newId: "exec")
            try await service.kill(id: "web", processID: "exec", instance: instance, signal: "KILL")
            #expect(await host.runtime.signals == [["web", "exec"]])
            #expect(try await Self.container("exec", in: service)?.status == .running)
            // The runtime knows the init process by the old name, and a new handle would take it for the new one.
            let process = Fixture.configuration(id: "web").initProcess
            for id in ["web", "exec"] {
                await Fixture.expectError(.exists) { try await service.createProcess(id: "exec", processID: id, config: process, stdio: []) }
            }
        }
    }

    /// The new container must not take the helper of the renamed one along.
    @Test
    func deletingContainerWithOldNameKeepsRenamedOne() async throws {
        try await Self.withHost { host in
            for id in ["web", "other"] {
                try host.add(Fixture.configuration(id: id))
            }
            await host.runtime.leaveRunning("web")
            let service = try await host.boot()
            try await service.rename(id: "web", newId: "api")
            try await service.rename(id: "other", newId: "web")
            try await service.delete(id: "web", force: false)
            #expect(await host.runtime.helpers == ["web"])
            #expect(try await Self.container("api", in: service)?.status == .running)
        }
    }

    @Test(arguments: [true, false])
    func exitIsHandledUnderTheNewName(crashes: Bool) async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "web"))
            try Fixture.autoRemove(at: host.bundle("web").path)
            await host.runtime.leaveRunning("web")
            var service = try await host.boot()
            try await service.rename(id: "web", newId: "api")
            if crashes {
                service = try await host.boot()
                #expect(try await Self.container("api", in: service)?.status == .running)
            }
            // The server that crashed still runs here: keep it from removing the helper before `service` has the exit code.
            await host.runtime.hold(.deregister("web"))
            await host.runtime.exit("web", code: 7)
            try await Fixture.eventually("exit is handled") { [service] in try await service.list().isEmpty }
            await host.runtime.release(.deregister("web"))
            try await Fixture.eventually("helper is gone") { await host.runtime.helpers.isEmpty }
            try await Fixture.eventually("bundle is gone") { !FileManager.default.fileExists(atPath: host.bundle("api").path.path) }
            #expect(try await service.wait(id: "api", processID: "api").exitCode == 7)
        }
    }

    /// An exit or a stop that waits for the rename finds the container it was for.
    @Test
    func stopDuringRenameEndsTheRenamedContainer() async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "web"))
            await host.runtime.leaveRunning("web")
            let service = try await host.boot()
            await host.runtime.hold(.stop("web"))
            let stop = Task { try await service.stop(id: "web", options: .default) }
            try await Fixture.eventually("stop") { await host.runtime.isHeld(.stop("web")) }
            try await service.rename(id: "web", newId: "api")
            await host.runtime.release(.stop("web"))
            try await stop.value
            #expect(try await Self.container("api", in: service)?.status == .stopped)
            #expect(await host.runtime.helpers.isEmpty)
        }
    }

    /// Where the API server crashed, by what the rename had done.
    enum CrashPoint: CaseIterable {
        case recorded, onNetwork, moved, stored
    }

    @Test(arguments: CrashPoint.allCases)
    func bootFinishesOrUndoesInterruptedRename(point: CrashPoint) async throws {
        try await Self.withHost { host in
            let previous = Fixture.configuration(id: "web")
            let renamed = previous.renamed(to: "api", dnsDomain: "test")
            try host.add(previous)
            try host.add(Fixture.guestConfiguration(id: "guest", pod: "web"))
            try await host.attach("web", at: "192.168.70.2")
            await host.runtime.leaveRunning("guest", in: "web")
            try host.bundle("web").setRuntimeRecord(.init(runtimeID: "web", instance: UUID(), isRenamed: true))
            if point != .recorded {
                _ = try await host.network.attach("api.test.", at: "192.168.70.2")
            }
            if point == .moved || point == .stored {
                try FileManager.default.moveItem(at: host.bundle("web").path, to: host.bundle("api").path)
            }
            if point == .stored {
                let guest = ContainersService.GuestBundle(path: host.bundle("guest").path, configuration: try host.bundle("guest").configuration)
                try ContainersService.finishRename(
                    at: host.bundle("api").path, from: host.bundle("web").path, configuration: renamed, guests: [guest.sharingNetwork(of: "api")])
            }

            let service = try await host.boot()
            let id = point == .recorded || point == .onNetwork ? "web" : "api"
            #expect(Set(try await service.list().map(\.id)) == [id, "guest"])
            for container in try await service.list() {
                #expect(container.status == .running)
                #expect(container.networks.map(\.hostname) == ["\(id).test."])
            }
            #expect(try await Self.container("guest", in: service)?.configuration.networkContainer == id)
            #expect(await host.network.hostnames == ["192.168.70.2": "\(id).test."])
            #expect(await host.runtime.helpers == ["web"])
            for id in ["guest", id] {
                try await service.stop(id: id, options: .default)
            }
            #expect(await host.runtime.helpers.isEmpty)
        }
    }

    @Test
    func failureOnTheNetworkLeavesTheOldName() async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "web"))
            try await host.attach("web", at: "192.168.70.2")
            let service = try await host.boot()
            await host.network.fail("api.test.")
            await Fixture.expectError(.timeout) { try await service.rename(id: "web", newId: "api") }
            #expect(try await Self.container("web", in: service)?.status == .running)
            #expect(await host.network.hostnames == ["192.168.70.2": "web.test."])
            #expect(try host.bundle("web").configuration.id == "web")
            #expect(!FileManager.default.fileExists(atPath: host.bundle("api").path.path))
            try await service.rename(id: "web", newId: "db")
            #expect(await host.network.hostnames == ["192.168.70.2": "db.test."])
        }
    }

    @Test
    func podAndGuestAreRenamedWhileRunning() async throws {
        try await Self.withHost { host in
            try host.add(Fixture.configuration(id: "pod"))
            try host.add(Fixture.guestConfiguration(id: "guest", pod: "pod"))
            try await host.attach("pod", at: "192.168.70.2", isRunning: false)
            var service = try await host.boot()
            for id in ["pod", "guest"] {
                try await Self.start(id, in: service)
            }
            try await service.rename(id: "pod", newId: "pod2")
            try await service.rename(id: "guest", newId: "guest2")
            let guest = try #require(try await Self.container("guest2", in: service))
            #expect(guest.configuration.networkContainer == "pod2")
            #expect(guest.networks.map(\.hostname) == ["pod2.test."])

            // Another guest with the old name runs in the same VM.
            try host.add(Fixture.guestConfiguration(id: "guest", pod: "pod2"))
            service = try await host.boot()
            #expect(try await Self.container("guest2", in: service)?.status == .running)
            #expect(try await Self.container("guest", in: service)?.status == .stopped)
            try await Self.start("guest", in: service)

            // The pod's container stops, is renamed while its VM runs on, and starts there again.
            try await service.stop(id: "pod2", options: .default)
            try await service.rename(id: "pod2", newId: "pod3")
            #expect(await host.network.hostnames == ["192.168.70.2": "pod3.test."])
            service = try await host.boot()
            try await Self.start("pod3", in: service)
            #expect(await host.runtime.helpers == ["pod"])

            // Deleted, its VM keeps running the guests until they stop.
            try await service.delete(id: "pod3", force: true)
            service = try await host.boot()
            for id in ["guest", "guest2"] {
                #expect(try await Self.container(id, in: service)?.status == .running)
                #expect(try await Self.container(id, in: service)?.networks.map(\.hostname) == ["pod3.test."])
                #expect(await host.runtime.helpers == ["pod"])
                try await service.stop(id: id, options: .default)
            }
            #expect(await host.runtime.helpers.isEmpty)
        }
    }
}
