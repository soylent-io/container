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

import ContainerPlugin
import ContainerTestSupport
import Darwin
import Foundation
import Testing

/// Kills the API server, so no other test may run meanwhile.
@Suite(.serialized)
struct TestCLIAPIServerCrashSerial {
    private static func killAPIServer(signal: Int32 = SIGKILL) async throws {
        let label = "\(try ServiceManager.getDomainString())/com.apple.container.apiserver"
        try ServiceManager.kill(fullServiceLabel: label, signal: signal)
        // It is sent, and the process may still answer.
        try await Task.sleep(for: .seconds(1))
    }

    private static func apiServerPID() throws -> String? {
        let launchctl = Process()
        launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        launchctl.arguments = ["list"]
        let output = Pipe()
        launchctl.standardOutput = output
        try launchctl.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        launchctl.waitUntilExit()
        // The PID, or "-" if it doesn't run, the last status and the label.
        let job = text.split(separator: "\n").map { $0.split(separator: "\t") }.first { $0.last == "com.apple.container.apiserver" }
        return job?.first.flatMap { $0 == "-" ? nil : String($0) }
    }

    /// Without a request to it.
    @Test func startsAgainAfterCrash() async throws {
        try await ContainerFixture.with { f in
            // Starts it, if a test before killed it.
            _ = try f.run(["list"])
            let before = try #require(try Self.apiServerPID())
            try await Self.killAPIServer(signal: SIGTRAP)
            // Launchd waits up to 10 seconds if it was started just before.
            try await f.retry(attempts: 30, delay: .seconds(1)) {
                guard let pid = try Self.apiServerPID() else { return false }
                return pid != before
            }
        }
    }

    @Test func containersKeepRunning() async throws {
        try await ContainerFixture.with { f in
            try await f.withContainer(image: WarmupImage.alpine320.rawValue, autoRemove: false) { name in
                try f.doExec(name, cmd: ["touch", "/dev/shm/marker"])
                let before = try f.inspectContainer(name)

                // The next command starts it again.
                try await Self.killAPIServer()
                let after = try f.inspectContainer(name)
                #expect(after.status.state == "running")
                #expect(after.networks.map(\.ipv4Address) == before.networks.map(\.ipv4Address))
                // Lost if the container was started again.
                try f.assertContainerHasFile(name, at: "/dev/shm/marker")

                try f.doStop(name)
                #expect(try f.getContainerStatus(name) == "stopped")
                try f.doStart(name)
                #expect(try f.getContainerStatus(name) == "running")
            }
        }
    }

    @Test func attachedExecKeepsRunning() async throws {
        try await ContainerFixture.with { f in
            try await f.withContainer(image: WarmupImage.alpine320.rawValue, autoRemove: false) { name in
                let exec = Task.detached {
                    try f.run(["exec", name, "sh", "-c", "touch /dev/shm/started; sleep 10; echo done; exit 7"])
                }
                try await f.retry(attempts: 50, delay: .milliseconds(100)) { try f.containerHasFile(name, at: "/dev/shm/started") }
                try await Self.killAPIServer()
                let result = try await exec.value
                #expect(result.status == 7)
                #expect(result.output.contains("done"))
            }
        }
    }
}
