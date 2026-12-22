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

/// `container update` with mount flags: mounts of a stopped container, changed in place.
@Suite
struct TestCLIUpdateMounts {
    /// Creates `<testDir>/<name>` holding `contents` and returns its path.
    private static func write(_ f: ContainerFixture, _ name: String, _ contents: String) throws -> String {
        let path = "\(f.testDir.string)/\(name)"
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try contents.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    @Test func testUpdateMountsOfStoppedContainer() async throws {
        try await ContainerFixture.with { f in
            let name = "\(f.testID)-c"
            f.addCleanup { try f.doRemoveIfExists(name, force: true, ignoreFailure: true) }
            _ = try Self.write(f, "old/a.txt", "old")
            _ = try Self.write(f, "new/b.txt", "new")
            let file = try Self.write(f, "staged/first", "first")
            let oldDir = "\(f.testDir.string)/old"
            let newDir = "\(f.testDir.string)/new"
            try f.run(["create", "--name", name, "-v", "\(oldDir):/old", WarmupImage.alpine320.rawValue, "sleep", "infinity"]).check()

            // Never started: replace the directory mount with another one and add a file mount.
            let updated = try f.run(["update", "--mount-rm", "/old", "-v", "\(newDir):/new", "-v", "\(file):/etc/staged", name]).check()
            #expect(updated.output.trimmingCharacters(in: .whitespacesAndNewlines) == name)
            try f.doStart(name)
            try await f.waitForContainerRunning(name)
            #expect(try f.doExec(name, cmd: ["cat", "/new/b.txt"]) == "new")
            #expect(try f.doExec(name, cmd: ["cat", "/etc/staged"]) == "first")
            #expect(try f.run(["exec", name, "test", "-e", "/old/a.txt"]).status != 0, "the removed mount should be gone")

            // Not while it runs.
            let running = try f.run(["update", "--mount-rm", "/new", name])
            #expect(running.status != 0)
            #expect(running.error.contains("must be stopped"), "stderr: \(running.error)")

            // After it ran: replace the file mount, keeping the container's ID and root filesystem.
            try f.doExec(name, cmd: ["touch", "/rootfs-marker"])
            try f.doStop(name)
            let second = try Self.write(f, "staged/second", "second")
            try f.run(["update", "-v", "\(second):/etc/staged", name]).check()
            try f.doStart(name)
            try await f.waitForContainerRunning(name)
            #expect(try f.doExec(name, cmd: ["cat", "/etc/staged"]) == "second")
            #expect(try f.run(["exec", name, "test", "-e", "/rootfs-marker"]).status == 0, "the root filesystem should be kept")
            #expect(try f.getContainerId(name) == name)
        }
    }

    @Test func testUpdateMountsOfPodContainerWhileGuestRuns() async throws {
        try await ContainerFixture.with { f in
            let pod = "\(f.testID)-pod"
            let guest = "\(f.testID)-guest"
            f.addCleanup {
                try f.doRemoveIfExists(guest, force: true, ignoreFailure: true)
                try f.doRemoveIfExists(pod, force: true, ignoreFailure: true)
            }
            _ = try Self.write(f, "shared/c.txt", "shared")
            let file = try Self.write(f, "staged/pod", "pod")
            let sharedDir = "\(f.testDir.string)/shared"
            try await f.doLongRun(name: pod, autoRemove: false, waitUntilRunning: true)
            try await f.doLongRun(name: guest, args: ["--network", "container:\(pod)"], autoRemove: false, waitUntilRunning: true)

            // The pod container stops; its VM keeps running the guest and takes the new share when it starts again.
            try f.doStop(pod)
            try f.run(["update", "-v", "\(sharedDir):/shared", "-v", "\(file):/etc/staged", pod]).check()
            try f.doStart(pod)
            try await f.waitForContainerRunning(pod)
            #expect(try f.doExec(pod, cmd: ["cat", "/shared/c.txt"]) == "shared")
            #expect(try f.doExec(pod, cmd: ["cat", "/etc/staged"]) == "pod")
            #expect(try f.getContainerStatus(guest) == "running")

            // The guest's mounts change the same way.
            try f.doStop(guest)
            try f.run(["update", "-v", "\(sharedDir):/guest-shared", guest]).check()
            try f.doStart(guest)
            try await f.waitForContainerRunning(guest)
            #expect(try f.doExec(guest, cmd: ["cat", "/guest-shared/c.txt"]) == "shared")
        }
    }

    @Test func testUpdateRejectsMemoryWithMounts() async throws {
        try await ContainerFixture.with { f in
            let result = try f.run(["update", "--memory", "1G", "--tmpfs", "/scratch", "\(f.testID)-c"])
            #expect(result.status != 0)
            #expect(result.error.contains("update them separately"), "stderr: \(result.error)")
        }
    }
}
