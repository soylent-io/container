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
    private static let runtimeName = "container-runtime-linux"

    private let log = Logger(label: "test")

    private static func installRuntime(appRoot: URL) throws -> URL {
        let plugins = appRoot.appendingPathComponent("plugins")
        let bin = plugins.appendingPathComponent(runtimeName).appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let config = """
            abstract = "test runtime"

            [servicesConfig]
            loadAtBoot = false
            runAtLoad = false
            defaultArguments = []

            [[servicesConfig.services]]
            type = "runtime"
            """
        try config.write(to: plugins.appendingPathComponent(runtimeName).appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        let binary = bin.appendingPathComponent(runtimeName)
        try "#!/bin/sh\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        return plugins
    }

    private static func configuration(id: String, labels: [String: String] = [:]) -> ContainerConfiguration {
        let image = ImageDescription(
            reference: "docker.io/library/alpine:latest",
            descriptor: .init(
                mediaType: "application/vnd.oci.image.manifest.v1+json",
                digest: "sha256:" + String(repeating: "0", count: 64),
                size: 0
            )
        )
        let process = ProcessConfiguration(
            executable: "/bin/sh",
            arguments: [],
            environment: [],
            workingDirectory: "/",
            terminal: false,
            user: .id(uid: 0, gid: 0),
            supplementalGroups: [],
            rlimits: []
        )
        var config = ContainerConfiguration(id: id, image: image, process: process)
        config.labels = labels
        config.networks = [AttachmentConfiguration(network: "default", options: AttachmentOptions(hostname: "\(id).test."))]
        return config
    }

    /// Writes a created container's bundle into `containers/<directory>`, as `create` and a first start leave it.
    @discardableResult
    private static func createBundle(appRoot: URL, directory: String, configuration: ContainerConfiguration, autoRemove: Bool = false) throws -> URL {
        let path = appRoot.appendingPathComponent("containers").appendingPathComponent(directory)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let runtimeConfig = RuntimeConfiguration(
            path: path,
            initialFilesystem: .block(format: "ext4", source: "/init.ext4", destination: "/", options: ["ro"]),
            kernel: Kernel(path: URL(fileURLWithPath: "/kernel"), platform: .linuxArm),
            containerConfiguration: configuration,
            options: ContainerCreateOptions(autoRemove: autoRemove)
        )
        try runtimeConfig.writeRuntimeConfiguration()
        let bundle = ContainerResource.Bundle(path: path)
        try bundle.set(configuration: configuration)
        try bundle.write(filename: "options.json", value: ContainerCreateOptions(autoRemove: autoRemove))
        try bundle.write(filename: "kernel.json", value: Kernel(path: path.appendingPathComponent("kernel.bin"), platform: .linuxArm))
        return path
    }

    /// A container sharing the network of `pod` (`--network container:<pod>`).
    private static func guestConfiguration(id: String, pod: String) -> ContainerConfiguration {
        var config = configuration(id: id)
        config.networks = []
        config.networkContainer = pod
        return config
    }

    /// The pod container ID stored in both configurations of the bundle at `path`.
    private static func storedNetworkContainers(at path: URL) throws -> [String?] {
        [
            try ContainerResource.Bundle(path: path).configuration.networkContainer,
            try RuntimeConfiguration.readRuntimeConfiguration(from: path).containerConfiguration?.networkContainer,
        ]
    }

    private func makeService(appRoot: URL) async throws -> ContainersService {
        let pluginLoader = try PluginLoader(
            appRoot: appRoot,
            installRoot: appRoot,
            logRoot: nil,
            pluginDirectories: [Self.installRuntime(appRoot: appRoot)],
            pluginFactories: [DefaultPluginFactory(logger: log)]
        )
        return try await ContainersService(
            appRoot: appRoot,
            pluginLoader: pluginLoader,
            containerSystemConfig: ContainerSystemConfig(dns: DNSConfig(domain: "test")),
            log: log
        )
    }

    private static func expectError(_ code: ContainerizationError.Code, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected \(code)")
        } catch let error as ContainerizationError {
            #expect(error.code == code, "\(error)")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test
    func renameMovesBundleAndRewritesId() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            let old = try Self.createBundle(appRoot: appRoot, directory: "web", configuration: Self.configuration(id: "web"))
            let service = try await makeService(appRoot: appRoot)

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
            let reloaded = try await makeService(appRoot: appRoot)
            #expect(try await reloaded.list().map { $0.id } == ["api"])
        }
    }

    @Test
    func renameRejectsUnknownTakenAndManaged() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            try Self.createBundle(appRoot: appRoot, directory: "web", configuration: Self.configuration(id: "web"))
            try Self.createBundle(appRoot: appRoot, directory: "db", configuration: Self.configuration(id: "db"))
            try Self.createBundle(
                appRoot: appRoot, directory: "node",
                configuration: Self.configuration(id: "node", labels: [ResourceLabelKeys.plugin: ResourcePluginValues.cluster]))
            let service = try await makeService(appRoot: appRoot)

            await Self.expectError(.notFound) { try await service.rename(id: "missing", newId: "api") }
            await Self.expectError(.exists) { try await service.rename(id: "web", newId: "db") }
            await Self.expectError(.exists) { try await service.rename(id: "web", newId: "web") }
            await Self.expectError(.invalidArgument) { try await service.rename(id: "node", newId: "api") }
            #expect(Set(try await service.list().map { $0.id }) == ["web", "db", "node"])
        }
    }

    @Test
    func renameRejectsHostnameOfAnotherContainer() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            try Self.createBundle(appRoot: appRoot, directory: "web", configuration: Self.configuration(id: "web"))
            var other = Self.configuration(id: "db")
            other.networks = [AttachmentConfiguration(network: "default", options: AttachmentOptions(hostname: "api.test."))]
            try Self.createBundle(appRoot: appRoot, directory: "db", configuration: other)
            let service = try await makeService(appRoot: appRoot)

            await Self.expectError(.exists) { try await service.rename(id: "web", newId: "api") }
            #expect(FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("containers/web").path))
        }
    }

    @Test
    func bootFinishesInterruptedRename() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            // The bundle was moved to `api`, but its files still name `web`.
            let old = appRoot.appendingPathComponent("containers").appendingPathComponent("web")
            let path = try Self.createBundle(appRoot: appRoot, directory: "api", configuration: Self.configuration(id: "web"))
            try ContainerResource.Bundle(path: path).write(
                filename: "kernel.json", value: Kernel(path: old.appendingPathComponent("kernel.bin"), platform: .linuxArm))

            let service = try await makeService(appRoot: appRoot)

            let snapshots = try await service.list()
            #expect(snapshots.map { $0.id } == ["api"])
            #expect(snapshots.first?.configuration.networks.first?.options.hostname == "api.test.")
            let bundle = ContainerResource.Bundle(path: path)
            #expect(try bundle.configuration.id == "api")
            #expect(try bundle.kernel.path.path == path.appendingPathComponent("kernel.bin").path)
        }
    }

    @Test
    func renamePodContainerUpdatesItsGuests() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            let containers = appRoot.appendingPathComponent("containers")
            try Self.createBundle(appRoot: appRoot, directory: "pod", configuration: Self.configuration(id: "pod"))
            try Self.createBundle(appRoot: appRoot, directory: "a", configuration: Self.guestConfiguration(id: "a", pod: "pod"))
            try Self.createBundle(appRoot: appRoot, directory: "b", configuration: Self.guestConfiguration(id: "b", pod: "pod"))
            try Self.createBundle(appRoot: appRoot, directory: "other", configuration: Self.guestConfiguration(id: "other", pod: "elsewhere"))
            let service = try await makeService(appRoot: appRoot)

            try await service.rename(id: "pod", newId: "pod2")

            for guest in ["a", "b"] {
                #expect(try Self.storedNetworkContainers(at: containers.appendingPathComponent(guest)) == ["pod2", "pod2"])
            }
            #expect(try Self.storedNetworkContainers(at: containers.appendingPathComponent("other")) == ["elsewhere", "elsewhere"])
            let pods = Dictionary(uniqueKeysWithValues: try await service.list().map { ($0.id, $0.configuration.networkContainer ?? "") })
            #expect(pods == ["pod2": "", "a": "pod2", "b": "pod2", "other": "elsewhere"])

            // The guests keep the pod container from being deleted under its new ID.
            await Self.expectError(.invalidState) { try await service.delete(id: "pod2", force: false) }

            let reloaded = try await makeService(appRoot: appRoot)
            #expect(Set(try await reloaded.list().filter { $0.configuration.networkContainer == "pod2" }.map { $0.id }) == ["a", "b"])
        }
    }

    @Test
    func renameGuestKeepsItsPodContainer() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            let containers = appRoot.appendingPathComponent("containers")
            try Self.createBundle(appRoot: appRoot, directory: "pod", configuration: Self.configuration(id: "pod"))
            try Self.createBundle(appRoot: appRoot, directory: "a", configuration: Self.guestConfiguration(id: "a", pod: "pod"))
            let service = try await makeService(appRoot: appRoot)

            try await service.rename(id: "a", newId: "a2")

            #expect(try ContainerResource.Bundle(path: containers.appendingPathComponent("a2")).configuration.id == "a2")
            #expect(try Self.storedNetworkContainers(at: containers.appendingPathComponent("a2")) == ["pod", "pod"])
            #expect(try await service.list().first { $0.id == "a2" }?.configuration.networkContainer == "pod")
            // The renamed guest still keeps the pod container.
            await Self.expectError(.invalidState) { try await service.delete(id: "pod", force: false) }
        }
    }

    @Test
    func bootFinishesInterruptedPodContainerRename() async throws {
        try await TemporaryStorage.withTempDir { root in
            let appRoot = URL(fileURLWithPath: root.string)
            let containers = appRoot.appendingPathComponent("containers")
            // The auto-remove pod container was moved to `pod2` and one of its guests updated; the other still names `pod`.
            try Self.createBundle(appRoot: appRoot, directory: "pod2", configuration: Self.configuration(id: "pod"), autoRemove: true)
            try Self.createBundle(appRoot: appRoot, directory: "a", configuration: Self.guestConfiguration(id: "a", pod: "pod2"))
            try Self.createBundle(appRoot: appRoot, directory: "b", configuration: Self.guestConfiguration(id: "b", pod: "pod"))

            let service = try await makeService(appRoot: appRoot)

            // The pod container is kept for its guests.
            #expect(Set(try await service.list().map { $0.id }) == ["pod2", "a", "b"])
            #expect(try ContainerResource.Bundle(path: containers.appendingPathComponent("pod2")).configuration.id == "pod2")
            for guest in ["a", "b"] {
                #expect(try Self.storedNetworkContainers(at: containers.appendingPathComponent(guest)) == ["pod2", "pod2"])
                #expect(try await service.list().first { $0.id == guest }?.configuration.networkContainer == "pod2")
            }
        }
    }

    @Test
    func renameRequiresStoppedContainerAndGuests() async throws {
        func state(_ id: String, _ status: RuntimeStatus, pod: String? = nil) -> ContainersService.ContainerState {
            let config = pod.map { Self.guestConfiguration(id: id, pod: $0) } ?? Self.configuration(id: id)
            return .init(snapshot: ContainerSnapshot(configuration: config, status: status, networks: [], startedDate: nil))
        }

        for status in [RuntimeStatus.running, .paused, .stopping, .unknown] {
            await Self.expectError(.invalidState) { try ContainersService.checkRenamable(state("pod", status), guests: []) }
        }
        for status in [RuntimeStatus.running, .paused] {
            await Self.expectError(.invalidState) {
                try ContainersService.checkRenamable(state("pod", .stopped), guests: [state("a", status, pod: "pod")])
            }
        }
        try ContainersService.checkRenamable(state("pod", .stopped), guests: [state("a", .stopped, pod: "pod")])
        try ContainersService.checkRenamable(state("a", .stopped, pod: "pod"), guests: [])
    }
}
