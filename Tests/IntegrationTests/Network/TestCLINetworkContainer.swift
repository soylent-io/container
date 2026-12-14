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

            // The guest can not be paused on its own, and the pod container can not be deleted under it.
            #expect(try f.run(["pause", guest]).status != 0)
            #expect(try f.run(["delete", "--force", pod]).status != 0)

            // Stopping the pod container stops the guest.
            try f.doStop(pod)
            try await f.retry(attempts: 30) { try f.getContainerStatus(guest) == "stopped" }
        }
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
