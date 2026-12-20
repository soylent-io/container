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

import ContainerTestSupport
import Foundation
import Testing

/// `--network container:<id>`: a container that runs in another container's VM and shares its network.
@Suite
struct TestCLINetworkContainer {
    @Test func testSharesNetworkOfRunningContainer() async throws {
        try await ContainerFixture.with { f in
            let pod = "\(f.testID)-pod"
            let guest = "\(f.testID)-guest"
            f.addCleanup {
                try? f.doRemove(guest, force: true)
                try? f.doRemove(pod, force: true)
            }

            // 7777 is 0x1E61 in /proc/net/tcp.
            try await f.doLongRun(
                name: pod, containerArgs: ["nc", "-lk", "-p", "7777"], autoRemove: false, waitUntilRunning: true)
            try await f.doLongRun(
                name: guest, args: ["--network", "container:\(pod)"], autoRemove: false, waitUntilRunning: true)

            // The guest sees the pod container's listening socket and has its address.
            let tcp = try f.doExec(guest, cmd: ["cat", "/proc/net/tcp", "/proc/net/tcp6"])
            let listening = tcp.split(separator: "\n").contains { $0.contains(":1E61 ") && $0.contains(" 0A ") }
            #expect(listening, "guest should see the pod's listener: \(tcp)")
            let podAddress = try #require(f.inspectContainer(pod).networks.first).ipv4Address.address
            let guestAddresses = try f.doExec(guest, cmd: ["ip", "-4", "addr"])
            #expect(guestAddresses.contains("\(podAddress)"))

            // The guest can not be paused on its own.
            #expect(try f.run(["pause", guest]).status != 0)

            // The guest keeps running, on the pod's network, after the pod container stops.
            try f.doStop(pod)
            #expect(try f.getContainerStatus(pod) == "stopped")
            try Self.expectRunsOnNetwork(f, guest, address: "\(podAddress)")

            // The pod container can't start again while the guest runs in its VM, and can once it stops.
            let start = try f.run(["start", pod])
            #expect(start.status != 0)
            #expect(start.error.contains("still run in its VM"), "\(start.error)")
            try f.doStop(guest)
            try f.doStart(pod)
            try await f.waitForContainerRunning(pod)
        }
    }

    @Test func testAutoRemovedPodKeepsGuestRunning() async throws {
        try await Self.withPodAndGuest(podAutoRemove: true) { f, pod, guest, podAddress in
            // An auto-remove pod container goes when it exits; its VM keeps serving the guest.
            try f.doStop(pod)
            try await f.retry(attempts: 30) { try f.run(["inspect", pod]).status != 0 }
            try Self.expectRunsOnNetwork(f, guest, address: podAddress)

            // Its ID can be used again once the guest stops.
            try f.doStop(guest)
            try await f.doLongRun(name: pod, autoRemove: true, waitUntilRunning: true)
        }
    }

    @Test func testForceDeletePodKeepsGuestRunning() async throws {
        try await Self.withPodAndGuest { f, pod, guest, podAddress in
            try f.doRemove(pod, force: true)
            #expect(try f.run(["inspect", pod]).status != 0)
            try Self.expectRunsOnNetwork(f, guest, address: podAddress)

            // The old VM keeps the pod's hostname on the network while the guest runs.
            let create = try f.run(["create", "--name", pod, WarmupImage.alpine320.rawValue, "sleep", "infinity"])
            #expect(create.status != 0)
            #expect(create.error.contains("already exist"), "\(create.error)")
            try Self.expectRunsOnNetwork(f, guest, address: podAddress)
        }
    }

    @Test func testRecreatedPodTakesStoppedGuests() async throws {
        try await Self.withPodAndGuest { f, pod, guest, _ in
            try f.doStop(guest)
            try f.doStop(pod)

            // The pod container can be deleted under its stopped guest and created again.
            try f.doRemove(pod)
            try await f.doLongRun(name: pod, autoRemove: false, waitUntilRunning: true)
            let podAddress = try #require(f.inspectContainer(pod).networks.first).ipv4Address.address

            // The guest joins the new pod container.
            try f.doStart(guest)
            try await f.waitForContainerRunning(guest)
            try Self.expectRunsOnNetwork(f, guest, address: "\(podAddress)")
        }
    }

    /// Runs `body` with a running pod container, the pod's IPv4 address, and a running guest sharing its network.
    private static func withPodAndGuest(
        podAutoRemove: Bool = false,
        _ body: (ContainerFixture, _ pod: String, _ guest: String, _ podAddress: String) async throws -> Void
    ) async throws {
        try await ContainerFixture.with { f in
            let pod = "\(f.testID)-pod"
            let guest = "\(f.testID)-guest"
            f.addCleanup {
                try f.doRemoveIfExists(guest, force: true, ignoreFailure: true)
                try f.doRemoveIfExists(pod, force: true, ignoreFailure: true)
            }
            try await f.doLongRun(name: pod, autoRemove: podAutoRemove, waitUntilRunning: true)
            let podAddress = try #require(f.inspectContainer(pod).networks.first).ipv4Address.address
            try await f.doLongRun(
                name: guest, args: ["--network", "container:\(pod)"], autoRemove: false, waitUntilRunning: true)
            try await body(f, pod, guest, "\(podAddress)")
        }
    }

    /// Expects `guest` to run and to have `address`.
    private static func expectRunsOnNetwork(_ f: ContainerFixture, _ guest: String, address: String) throws {
        #expect(try f.getContainerStatus(guest) == "running")
        let addresses = try f.doExec(guest, cmd: ["ip", "-4", "addr"])
        #expect(addresses.contains(address), "\(addresses)")
    }

    @Test func testRefusesPublishedPorts() async throws {
        try await ContainerFixture.with { f in
            let pod = "\(f.testID)-pod"
            f.addCleanup { try? f.doRemove(pod, force: true) }
            try await f.doLongRun(name: pod, autoRemove: false, waitUntilRunning: true)

            let result = try f.run(["create", "--network", "container:\(pod)", "--publish", "8080:8080", WarmupImage.alpine320.rawValue])
            #expect(result.status != 0)
            #expect(result.error.contains("published ports"))
        }
    }

    @Test func testNeedsRunningContainer() async throws {
        try await ContainerFixture.with { f in
            let pod = "\(f.testID)-pod"
            let guest = "\(f.testID)-guest"
            f.addCleanup {
                try? f.doRemove(guest, force: true)
                try? f.doRemove(pod, force: true)
            }
            try f.doCreate(name: pod)
            try f.run(["create", "--name", guest, "--network", "container:\(pod)", WarmupImage.alpine320.rawValue, "sleep", "infinity"]).check()

            let result = try f.run(["start", guest])
            #expect(result.status != 0)
            #expect(result.error.contains("must be running"))
        }
    }
}
