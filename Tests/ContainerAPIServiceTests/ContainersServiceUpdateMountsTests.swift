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
import ContainerRuntimeClient
import ContainerTestSupport
import ContainerizationError
import Foundation
import Testing

@testable import ContainerAPIService

struct ContainersServiceUpdateMountsTests {
    private typealias Fixture = ContainersServiceFixture

    /// The mounts stored in both configurations of the bundle at `path`.
    private static func storedMounts(at path: URL) throws -> [[Filesystem]?] {
        [
            try ContainerResource.Bundle(path: path).configuration.mounts,
            try RuntimeConfiguration.readRuntimeConfiguration(from: path).containerConfiguration?.mounts,
        ]
    }

    private static func destinations(_ mounts: [Filesystem]) -> [String] {
        mounts.map { $0.destination }
    }

    @Test
    func updateMountsRewritesStoredConfiguration() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            let staged = appRoot.appendingPathComponent("staged")
            try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
            let file = staged.appendingPathComponent("hosts")
            try "x".write(to: file, atomically: true, encoding: .utf8)

            var config = Fixture.configuration(id: "web")
            config.mounts = [
                .virtiofs(source: staged.path, destination: "/old", options: []),
                .virtiofs(source: staged.path, destination: "/keep", options: []),
                .tmpfs(destination: "/tmp", options: []),
            ]
            let path = try Fixture.createBundle(appRoot: appRoot, directory: "web", configuration: config)
            let service = try await Fixture.makeService(appRoot: appRoot)

            try await service.updateMounts(
                id: "web",
                add: [
                    .virtiofs(source: file.path, destination: "/etc/hosts", options: ["ro"]),
                    .virtiofs(source: staged.path, destination: "/keep/", options: ["ro"]),
                ],
                remove: ["/old"])

            let expected = ["/keep/", "/tmp", "/etc/hosts"]
            let stored = try Self.storedMounts(at: path)
            #expect(stored.map { $0.map(Self.destinations) } == [expected, expected])
            #expect(stored.allSatisfy { $0?.first?.options == ["ro"] })
            #expect(try await service.list().first?.configuration.mounts.map { $0.destination } == expected)
            #expect(try ContainerResource.Bundle(path: path).configuration.id == "web")

            let reloaded = try await Fixture.makeService(appRoot: appRoot)
            #expect(try await reloaded.list().first?.configuration.mounts.map { $0.destination } == expected)
        }
    }

    @Test
    func updateMountsOfNeverStartedContainer() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            let path = try Fixture.createBundle(appRoot: appRoot, directory: "web", configuration: Fixture.configuration(id: "web"))
            // `create` writes only the runtime configuration; the runtime writes the bundle's at first start.
            try FileManager.default.removeItem(at: path.appendingPathComponent("config.json"))
            let service = try await Fixture.makeService(appRoot: appRoot)

            try await service.updateMounts(id: "web", add: [.virtiofs(source: appRoot.path, destination: "/data", options: [])], remove: [])

            #expect(!FileManager.default.fileExists(atPath: path.appendingPathComponent("config.json").path))
            let runtimeConfig = try RuntimeConfiguration.readRuntimeConfiguration(from: path)
            #expect(runtimeConfig.containerConfiguration?.mounts.map { $0.destination } == ["/data"])
            #expect(try await Fixture.makeService(appRoot: appRoot).list().first?.configuration.mounts.map { $0.destination } == ["/data"])
        }
    }

    @Test
    func updateMountsRejectsInvalidRequests() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            var config = Fixture.configuration(id: "web")
            config.mounts = [.virtiofs(source: appRoot.path, destination: "/data", options: [])]
            let path = try Fixture.createBundle(appRoot: appRoot, directory: "web", configuration: config)
            let service = try await Fixture.makeService(appRoot: appRoot)
            let missing = appRoot.appendingPathComponent("missing").path
            let share = Filesystem.virtiofs(source: appRoot.path, destination: "/new", options: [])

            await Fixture.expectError(.notFound) { try await service.updateMounts(id: "missing", add: [share], remove: []) }
            await Fixture.expectError(.notFound) { try await service.updateMounts(id: "web", add: [], remove: ["/nothing"]) }
            await Fixture.expectError(.invalidArgument) {
                try await service.updateMounts(id: "web", add: [.virtiofs(source: missing, destination: "/new", options: [])], remove: [])
            }
            await Fixture.expectError(.invalidArgument) {
                try await service.updateMounts(id: "web", add: [Filesystem(type: .virtiofs, source: "relative", destination: "/new", options: [])], remove: [])
            }
            await Fixture.expectError(.invalidArgument) {
                try await service.updateMounts(id: "web", add: [.virtiofs(source: appRoot.path, destination: "new", options: [])], remove: [])
            }
            await Fixture.expectError(.invalidArgument) { try await service.updateMounts(id: "web", add: [share, share], remove: []) }
            await Fixture.expectError(.invalidArgument) {
                try await service.updateMounts(id: "web", add: [.virtiofs(source: appRoot.path, destination: "/data", options: [])], remove: ["/data/"])
            }
            await Fixture.expectError(.notFound) { try await service.updateMounts(id: "web", add: [], remove: ["data"]) }

            #expect(try Self.storedMounts(at: path).map { $0.map(Self.destinations) } == [["/data"], ["/data"]])
            #expect(try await service.list().first?.configuration.mounts.map { $0.destination } == ["/data"])
        }
    }

    @Test
    func updatedMountsReplacesInPlace() throws {
        let a = Filesystem.virtiofs(source: "/a", destination: "/x", options: [])
        let b = Filesystem.virtiofs(source: "/b", destination: "/x/", options: [])
        let c = Filesystem.tmpfs(destination: "/y", options: [])
        let d = Filesystem.tmpfs(destination: "/x", options: ["size=1"])

        // Every mount at a replaced destination goes; the replacement takes the first one's place.
        let updated = try ContainersService.updatedMounts([a, c, b], add: [d], remove: [])
        #expect(updated.map { $0.destination } == ["/x", "/y"])
        #expect(updated.first?.options == ["size=1"])

        #expect(try ContainersService.updatedMounts([a, c, b], add: [], remove: ["/x"]).map { $0.destination } == ["/y"])
        #expect(try ContainersService.updatedMounts([], add: [d, c], remove: []).map { $0.destination } == ["/x", "/y"])
    }

    @Test
    func updateMountsRequiresStoppedContainer() async throws {
        let share = Filesystem.virtiofs(source: "/data", destination: "/data", options: [])
        let volume = Filesystem.volume(name: "v", format: "ext4", source: "/v.img", destination: "/v", options: [])
        func state(_ id: String, _ status: RuntimeStatus, pod: String? = nil, mounts: [Filesystem] = []) -> ContainersService.ContainerState {
            var config = pod.map { Fixture.guestConfiguration(id: id, pod: $0) } ?? Fixture.configuration(id: id)
            config.mounts = mounts
            return .init(snapshot: ContainerSnapshot(configuration: config, status: status, networks: [], startedDate: nil))
        }
        func check(_ state: ContainersService.ContainerState, to mounts: [Filesystem], activeGuests: [ContainersService.ContainerState] = []) throws {
            try ContainersService.checkMountsUpdatable(state, to: mounts, activeGuests: activeGuests)
        }

        for status in [RuntimeStatus.running, .paused, .stopping, .unknown] {
            await Fixture.expectError(.invalidState) { try check(state("pod", status), to: [share]) }
        }
        try check(state("pod", .stopped), to: [share, volume])
        try check(state("pod", .stopped, mounts: [volume]), to: [share])

        // A container sharing another's network always starts in a running VM.
        try check(state("a", .stopped, pod: "pod"), to: [share])
        try check(state("a", .stopped, pod: "pod", mounts: [volume]), to: [share])
        await Fixture.expectError(.unsupported) { try check(state("a", .stopped, pod: "pod"), to: [volume]) }

        // Its VM still runs containers sharing its network, with its block devices attached: it starts
        // again there, where shares can be added but block devices neither added nor dropped.
        let guests = [state("a", .running, pod: "pod")]
        try check(state("pod", .stopped, mounts: [volume]), to: [volume, share], activeGuests: guests)
        await Fixture.expectError(.unsupported) { try check(state("pod", .stopped), to: [volume], activeGuests: guests) }
        await Fixture.expectError(.unsupported) { try check(state("pod", .stopped, mounts: [volume]), to: [share], activeGuests: guests) }
        var rw = volume
        rw.options = ["rw"]
        try check(state("pod", .stopped, mounts: [volume]), to: [rw], activeGuests: guests)
        var readonly = volume
        readonly.options = ["ro"]
        await Fixture.expectError(.unsupported) { try check(state("pod", .stopped, mounts: [volume]), to: [readonly], activeGuests: guests) }
    }
}
