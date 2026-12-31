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

@Suite
struct TestCLIRename {
    @Test func testRenameStoppedContainer() async throws {
        try await ContainerFixture.with { f in
            let image = WarmupImage.alpine320.rawValue
            let name = "\(f.testID)-c"
            let newName = "\(f.testID)-r"
            try f.doCreate(name: name, image: image)
            f.addCleanup { try? f.doRemoveIfExists(name, force: true, ignoreFailure: true) }
            f.addCleanup { try? f.doRemoveIfExists(newName, force: true, ignoreFailure: true) }

            let renamed = try f.run(["rename", name, newName]).check()
            #expect(renamed.output.trimmingCharacters(in: .whitespacesAndNewlines) == newName)

            #expect(try f.getContainerId(newName) == newName)
            #expect(try f.getContainerStatus(newName) == "stopped")
            #expect(try f.run(["inspect", name]).status != 0, "old name should be gone")

            try f.doStart(newName)
            try await f.waitForContainerRunning(newName)
            #expect(try f.getContainerId(newName) == newName)
        }
    }

    @Test func testRenameRunningContainer() async throws {
        try await ContainerFixture.with { f in
            let image = WarmupImage.alpine320.rawValue
            let name = "\(f.testID)-c"
            let newName = "\(f.testID)-r"
            f.addCleanup {
                for name in [name, newName] {
                    try? f.doRemoveIfExists(name, force: true, ignoreFailure: true)
                }
            }
            try await f.doLongRun(name: name, image: image, autoRemove: false)
            try await f.waitForContainerRunning(name)
            let address = try f.inspectContainer(name).networks.first?.ipv4Address
            let bootID = try f.doExec(name, cmd: ["cat", "/proc/sys/kernel/random/boot_id"])

            try f.run(["rename", name, newName]).check()

            #expect(try f.getContainerStatus(newName) == "running")
            #expect(try f.run(["inspect", name]).status != 0, "old name should be gone")
            #expect(try f.inspectContainer(newName).networks.first?.ipv4Address == address)
            #expect(try f.doExec(newName, cmd: ["cat", "/proc/sys/kernel/random/boot_id"]) == bootID)
            try f.run(["logs", newName]).check()

            // The old name is free, also to run.
            try await f.doLongRun(name: name, image: image, autoRemove: false)
            try await f.waitForContainerRunning(name)
            #expect(try f.doExec(name, cmd: ["cat", "/proc/sys/kernel/random/boot_id"]) != bootID)

            try f.doStop(newName)
            #expect(try f.getContainerStatus(name) == "running")
            try f.doStart(newName)
            try await f.waitForContainerRunning(newName)
        }
    }

    @Test func testRenameToExistingNameFails() async throws {
        try await ContainerFixture.with { f in
            let image = WarmupImage.alpine320.rawValue
            let first = "\(f.testID)-a"
            let second = "\(f.testID)-b"
            try f.doCreate(name: first, image: image)
            f.addCleanup { try? f.doRemoveIfExists(first, ignoreFailure: true) }
            try f.doCreate(name: second, image: image)
            f.addCleanup { try? f.doRemoveIfExists(second, ignoreFailure: true) }

            let result = try f.run(["rename", first, second])
            #expect(result.status != 0, "renaming to an existing name should fail")
            #expect(try f.getContainerId(first) == first)
        }
    }

    @Test func testRenamePodContainerAndGuest() async throws {
        try await ContainerFixture.with { f in
            let image = WarmupImage.alpine320.rawValue
            let pod = "\(f.testID)-pod"
            let newPod = "\(f.testID)-pod2"
            let guest = "\(f.testID)-guest"
            let newGuest = "\(f.testID)-guest2"
            f.addCleanup {
                for name in [guest, newGuest, pod, newPod] {
                    try? f.doRemoveIfExists(name, force: true, ignoreFailure: true)
                }
            }
            try f.doCreate(name: pod, image: image)
            try f.doCreate(name: guest, image: image, networks: ["container:\(pod)"])

            // The guest follows its pod container to the new name.
            try f.run(["rename", pod, newPod]).check()
            try f.run(["rename", guest, newGuest]).check()
            try f.doStart(newPod)
            try await f.waitForContainerRunning(newPod)
            try f.doStart(newGuest)
            try await f.waitForContainerRunning(newGuest)

            // Also while they run.
            try f.run(["rename", newPod, pod]).check()
            try f.run(["rename", newGuest, guest]).check()
            for name in [pod, guest] {
                #expect(try f.getContainerStatus(name) == "running")
                _ = try f.doExec(name, cmd: ["true"])
            }
        }
    }
}
