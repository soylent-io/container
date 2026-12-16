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
struct TestCLIUpdateCommand {
    @Test func testUpdateMemory() async throws {
        try await ContainerFixture.with { f in
            let c = "\(f.testID)-c"
            f.addCleanup { try? f.doRemove(c, force: true) }
            try await f.doLongRun(name: c, args: ["--memory", "1G"], autoRemove: false, waitUntilRunning: true)

            func memFreeMiB() throws -> Int {
                let line = try f.doExec(c, cmd: ["grep", "MemFree", "/proc/meminfo"])
                return (line.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0) / 1024
            }
            func memoryMax() throws -> String {
                try f.doExec(c, cmd: ["cat", "/sys/fs/cgroup/memory.max"]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let free = try memFreeMiB()

            // The limit goes to the cgroup, and the VM gives the rest back to the host.
            try f.run(["update", "--memory", "256M", c]).check()
            #expect(try memoryMax() == "268435456")
            try await f.retry(attempts: 30) { try memFreeMiB() < free - 500 }

            try f.run(["update", "--memory", "1G", c]).check()
            #expect(try memoryMax() == "1073741824")
            try await f.retry(attempts: 30) { try memFreeMiB() > free - 100 }

            // Not above the memory the container started with, and only while running.
            let tooMuch = try f.run(["update", "--memory", "2G", c])
            #expect(tooMuch.status != 0)
            #expect(tooMuch.error.contains("started with"))
            try f.doStop(c)
            #expect(try f.run(["update", "--memory", "512M", c]).status != 0)
        }
    }
}
