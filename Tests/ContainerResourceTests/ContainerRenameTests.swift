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

import Containerization
import ContainerizationExtras
import Foundation
import Testing

@testable import ContainerResource

struct ContainerConfigurationRenameTests {
    private func config(id: String, hostnames: [String], aliases: [String] = []) -> ContainerConfiguration {
        var config = makeTestConfiguration(id: id)
        config.networks = hostnames.enumerated().map { index, hostname in
            AttachmentConfiguration(
                network: "net\(index)",
                options: AttachmentOptions(hostname: hostname, mtu: 1280, aliases: index == 0 ? aliases : [])
            )
        }
        return config
    }

    private func hostnames(_ config: ContainerConfiguration) -> [String] {
        config.networks.map { $0.options.hostname }
    }

    // old id, stored hostnames, new id, default domain, expected hostnames
    static let hostnameCases: [(String, [String], String, String?, [String])] = [
        ("web", ["web.test.", "web"], "api", "test", ["api.test.", "api"]),
        ("web", ["web", "web"], "api", nil, ["api", "api"]),
        ("web", ["web.test."], "api.example.com", "test", ["api.example.com."]),
        ("web", ["web"], "api.example.com", nil, ["api.example.com."]),
        ("web.example.com", ["web.example.com.", "web.example.com"], "api", "test", ["api.test.", "api"]),
        ("web.example.com", ["web.example.com."], "api", nil, ["api"]),
        // The default domain changed since the container was created: the hostname is not a default one.
        ("web", ["web.test."], "api", "other", ["web.test."]),
    ]

    @Test(arguments: hostnameCases)
    func defaultHostnamesFollowTheId(oldId: String, stored: [String], newId: String, domain: String?, expected: [String]) {
        let renamed = config(id: oldId, hostnames: stored).renamed(to: newId, dnsDomain: domain)
        #expect(renamed.id == newId)
        #expect(hostnames(renamed) == expected)
    }

    @Test
    func otherHostnamesAreKept() {
        let renamed = config(id: "web", hostnames: ["custom.test.", "web.test.", "webby"]).renamed(to: "api", dnsDomain: "test")
        #expect(hostnames(renamed) == ["custom.test.", "web.test.", "webby"])
    }

    @Test
    func aliasesBelowTheHostnameMove() throws {
        let original = config(id: "web", hostnames: ["web.test."], aliases: ["db.test", ".web.test", "v1.web.test", "web.test.example"])
        let renamed = original.renamed(to: "api", dnsDomain: "test")
        let options = try #require(renamed.networks.first).options
        #expect(renamed.networks.first?.network == "net0")
        #expect(options.mtu == 1280)
        #expect(options.aliases == ["db.test", ".api.test", "v1.api.test", "web.test.example"])
    }

    @Test
    func aliasesAreKeptWithABareHostname() throws {
        let original = config(id: "test", hostnames: ["test"], aliases: ["api.example.test", ".example.test"])
        let options = try #require(original.renamed(to: "prod", dnsDomain: nil).networks.first).options
        #expect(options.hostname == "prod")
        #expect(options.aliases == ["api.example.test", ".example.test"])
    }

    @Test
    func requestedAddressesAreKept() throws {
        var original = makeTestConfiguration(id: "web")
        let ipv4 = try IPv4Address("192.168.64.50")
        let ipv6 = try IPv6Address("fd00:70::50")
        original.networks = [
            AttachmentConfiguration(network: "net0", options: AttachmentOptions(hostname: "web.test.", ipv4Address: ipv4, ipv6Address: ipv6))
        ]
        let options = try #require(original.renamed(to: "api", dnsDomain: "test").networks.first).options
        #expect(options.hostname == "api.test.")
        #expect(options.ipv4Address == ipv4)
        #expect(options.ipv6Address == ipv6)
    }
}

struct BundleRelocateTests {
    @Test
    func rebasesBundlePathsAndWritesConfiguration() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("bundle-relocate-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let old = root.appendingPathComponent("web")
        let new = root.appendingPathComponent("api")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)

        let bundle = ContainerResource.Bundle(path: old)
        try bundle.write(filename: "kernel.json", value: Kernel(path: old.appendingPathComponent("kernel.bin"), platform: .linuxArm))
        try bundle.setContainerRootFs(
            fs: .block(format: "ext4", source: old.appendingPathComponent("rootfs.ext4").path, destination: "/", options: []))
        try bundle.set(configuration: makeTestConfiguration(id: "web"))

        try fm.moveItem(at: old, to: new)
        let moved = ContainerResource.Bundle(path: new)
        try moved.relocate(from: old, configuration: makeTestConfiguration(id: "api"))

        #expect(try moved.kernel.path.path == new.appendingPathComponent("kernel.bin").path)
        #expect(try moved.containerRootfs.source == new.appendingPathComponent("rootfs.ext4").path)
        #expect(try moved.configuration.id == "api")
    }

    @Test
    func keepsPathsOutsideTheBundleAndSkipsMissingFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("bundle-relocate-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let old = root.appendingPathComponent("web")
        let new = root.appendingPathComponent("api")
        try fm.createDirectory(at: new, withIntermediateDirectories: true)

        let bundle = ContainerResource.Bundle(path: new)
        // A sibling whose name starts with the old bundle's name is not inside it.
        let override = root.appendingPathComponent("web-rootfs.ext4").path
        try bundle.setContainerRootFs(fs: .block(format: "ext4", source: override, destination: "/", options: []))

        try bundle.relocate(from: old, configuration: makeTestConfiguration(id: "api"))

        #expect(try bundle.containerRootfs.source == override)
        #expect(!fm.fileExists(atPath: new.appendingPathComponent("kernel.json").path))
        #expect(!fm.fileExists(atPath: new.appendingPathComponent("config.json").path))
    }
}
