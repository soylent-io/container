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

import ContainerPersistence
import ContainerPlugin
import ContainerResource
import ContainerRuntimeClient
import ContainerTestSupport
import Containerization
import ContainerizationError
import Foundation
import Logging
import Testing

@testable import ContainerAPIService

struct ContainersServiceRenameTests {
    private typealias Fixture = ContainersServiceFixture

    @Test
    func renameMovesBundleAndRewritesId() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            let old = try Fixture.createBundle(appRoot: appRoot, directory: "web", configuration: Fixture.configuration(id: "web"))
            let service = try await Fixture.makeService(appRoot: appRoot)

            try await service.rename(id: "web", newId: "api")

            let new = appRoot.appendingPathComponent("containers").appendingPathComponent("api")
            #expect(!FileManager.default.fileExists(atPath: old.path))
            let snapshots = try await service.list()
            #expect(snapshots.map { $0.id } == ["api"])
            #expect(snapshots.first?.configuration.networks.first?.options.hostname == "api.test.")

            let bundle = ContainerResource.Bundle(path: new)
            #expect(try bundle.configuration.id == "api")
            #expect(try bundle.configuration.networks.first?.options.hostname == "api.test.")
            #expect(try bundle.kernel.path.path == new.appendingPathComponent("kernel.bin").path)
            let runtimeConfig = try RuntimeConfiguration.readRuntimeConfiguration(from: new)
            #expect(runtimeConfig.path.path == new.path)
            #expect(runtimeConfig.containerConfiguration?.id == "api")

            // The renamed container loads under its new ID.
            let reloaded = try await Fixture.makeService(appRoot: appRoot)
            #expect(try await reloaded.list().map { $0.id } == ["api"])
        }
    }

    @Test
    func renameRejectsUnknownTakenAndManaged() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            try Fixture.createBundle(appRoot: appRoot, directory: "web", configuration: Fixture.configuration(id: "web"))
            try Fixture.createBundle(appRoot: appRoot, directory: "db", configuration: Fixture.configuration(id: "db"))
            try Fixture.createBundle(
                appRoot: appRoot, directory: "node",
                configuration: Fixture.configuration(id: "node", labels: [ResourceLabelKeys.plugin: ResourcePluginValues.cluster]))
            let service = try await Fixture.makeService(appRoot: appRoot)

            await Fixture.expectError(.notFound) { try await service.rename(id: "missing", newId: "api") }
            await Fixture.expectError(.exists) { try await service.rename(id: "web", newId: "db") }
            await Fixture.expectError(.exists) { try await service.rename(id: "web", newId: "web") }
            await Fixture.expectError(.invalidArgument) { try await service.rename(id: "node", newId: "api") }
            #expect(Set(try await service.list().map { $0.id }) == ["web", "db", "node"])
        }
    }

    @Test
    func renameRejectsHostnameOfAnotherContainer() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            try Fixture.createBundle(appRoot: appRoot, directory: "web", configuration: Fixture.configuration(id: "web"))
            var other = Fixture.configuration(id: "db")
            other.networks = [AttachmentConfiguration(network: "default", options: AttachmentOptions(hostname: "api.test."))]
            try Fixture.createBundle(appRoot: appRoot, directory: "db", configuration: other)
            let service = try await Fixture.makeService(appRoot: appRoot)

            await Fixture.expectError(.exists) { try await service.rename(id: "web", newId: "api") }
            #expect(FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("containers/web").path))
        }
    }

    @Test
    func bootFinishesInterruptedRename() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            // The bundle was moved to `api`, but its files still name `web`.
            let old = appRoot.appendingPathComponent("containers").appendingPathComponent("web")
            let path = try Fixture.createBundle(appRoot: appRoot, directory: "api", configuration: Fixture.configuration(id: "web"))
            try ContainerResource.Bundle(path: path).write(
                filename: "kernel.json", value: Kernel(path: old.appendingPathComponent("kernel.bin"), platform: .linuxArm))

            let service = try await Fixture.makeService(appRoot: appRoot)

            let snapshots = try await service.list()
            #expect(snapshots.map { $0.id } == ["api"])
            #expect(snapshots.first?.configuration.networks.first?.options.hostname == "api.test.")
            let bundle = ContainerResource.Bundle(path: path)
            #expect(try bundle.configuration.id == "api")
            #expect(try bundle.kernel.path.path == path.appendingPathComponent("kernel.bin").path)
        }
    }

    @Test
    func renameRequiresStoppedContainer() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            try Fixture.createBundle(appRoot: appRoot, directory: "web", configuration: Fixture.configuration(id: "web"))
            let runtime = FakeRuntime()
            await runtime.leaveRunning("web")
            let service = try await Fixture.makeService(appRoot: appRoot, runtimeHelpers: runtime.runtimeHelpers, remainingHelpers: ["web"])

            await Fixture.expectError(.invalidState) { try await service.rename(id: "web", newId: "api") }
            try await service.stop(id: "web", options: .default)
            try await service.rename(id: "web", newId: "api")
            #expect(try await service.list().map(\.id) == ["api"])
        }
    }
}
