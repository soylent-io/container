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

import ContainerResource
import ContainerTestSupport
import Foundation
import Testing

@Suite
struct TestCLIMemoryReclaim {
    @Test func testIdleReclaimShrinksAndGrowsBack() async throws {
        try await ContainerFixture.with { f in
            let c = "\(f.testID)-c"
            f.addCleanup { try? f.doRemove(c, force: true) }
            // Sample every second, and count the VM idle after 3 seconds.
            let args = [
                "--memory", "1G", "--memory-reclaim", "balloon",
                "-l", "\(ResourceLabelKeys.memoryReclaimSampleInterval)=1",
                "-l", "\(ResourceLabelKeys.memoryReclaimIdleWindow)=3",
            ]
            try await f.doLongRun(name: c, args: args, autoRemove: false, waitUntilRunning: true)

            func balloon() throws -> ContainerStats {
                let result = try f.run(["stats", "--format", "json", "--no-stream", c]).check()
                return try #require(try JSONDecoder().decode([ContainerStats].self, from: result.outputData).first)
            }

            // Idle: the balloon takes memory from the guest.
            try await f.retry(attempts: 90) { (try balloon().memoryBalloonSizeBytes ?? 0) > 0 }

            // An exec session gives it all back at once.
            _ = try f.doExec(c, cmd: ["sleep", "30"], detach: true)
            try await f.retry(attempts: 30) {
                let stats = try balloon()
                return stats.memoryBalloonTargetBytes == 0 && stats.memoryBalloonSizeBytes == 0
            }
        }
    }
}
