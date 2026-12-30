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

/// Containers and a `ContainersService` over bundles in a temporary app root.
enum ContainersServiceFixture {
    private static let log = Logger(label: "test")

    static let runtimeName = "container-runtime-linux"

    static let kernel = Kernel(path: URL(fileURLWithPath: "/kernel"), platform: .linuxArm)

    static func installRuntime(appRoot: URL) throws -> URL {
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

    static func configuration(id: String, labels: [String: String] = [:]) -> ContainerConfiguration {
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
    static func createBundle(appRoot: URL, directory: String, configuration: ContainerConfiguration) throws -> URL {
        let path = appRoot.appendingPathComponent("containers").appendingPathComponent(directory)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let options = ContainerCreateOptions(autoRemove: false)
        let runtimeConfig = RuntimeConfiguration(
            path: path,
            initialFilesystem: .block(format: "ext4", source: "/init.ext4", destination: "/", options: ["ro"]),
            kernel: Self.kernel,
            containerConfiguration: configuration,
            options: options
        )
        try runtimeConfig.writeRuntimeConfiguration()
        let bundle = ContainerResource.Bundle(path: path)
        try bundle.set(configuration: configuration)
        try bundle.write(filename: "options.json", value: options)
        try bundle.write(filename: "kernel.json", value: Kernel(path: path.appendingPathComponent("kernel.bin"), platform: .linuxArm))
        return path
    }

    /// A container sharing the network of `pod` (`--network container:<pod>`).
    static func guestConfiguration(id: String, pod: String) -> ContainerConfiguration {
        var config = configuration(id: id)
        config.networks = []
        config.networkContainer = pod
        return config
    }

    static func makeService(
        appRoot: URL, runtimeHelpers: RuntimeHelpers? = nil, remainingHelpers: [String] = [], reconnectTimeout: Duration = .seconds(20)
    ) async throws -> ContainersService {
        let pluginLoader = try PluginLoader(
            appRoot: appRoot,
            installRoot: appRoot,
            logRoot: nil,
            pluginDirectories: [Self.installRuntime(appRoot: appRoot)],
            pluginFactories: [DefaultPluginFactory(logger: Self.log)]
        )
        return try await ContainersService(
            appRoot: appRoot,
            pluginLoader: pluginLoader,
            containerSystemConfig: ContainerSystemConfig(dns: DNSConfig(domain: "test")),
            log: Self.log,
            runtimeHelpers: runtimeHelpers ?? .launchd(loader: pluginLoader, debug: false),
            remainingHelpers: remainingHelpers.map { RuntimeHelper(runtime: Self.runtimeName, id: $0) },
            reconnectTimeout: reconnectTimeout
        )
    }

    /// Makes the service remove the container of the bundle at `path` when it exits.
    static func autoRemove(at path: URL) throws {
        try ContainerResource.Bundle(path: path).write(filename: "options.json", value: ContainerCreateOptions(autoRemove: true))
    }

    private struct TimedOut: Error {
        let what: String
    }

    static func eventually(_ what: String, _ condition: @Sendable () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                throw TimedOut(what: what)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    static func expectError(_ code: ContainerizationError.Code, _ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("expected \(code)")
        } catch let error as ContainerizationError {
            #expect(error.code == code, "\(error)")
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }
}
