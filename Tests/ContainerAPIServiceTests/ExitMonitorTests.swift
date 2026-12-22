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

import ContainerRuntimeClient
import Containerization
import Testing

struct ExitMonitorTests {
    private struct Failure: Error {}

    @Test(.timeLimit(.minutes(1)))
    func callsBackOnceWhenTheCallbackFails() async throws {
        let monitor = ExitMonitor()
        let (codes, continuation) = AsyncStream<Int32>.makeStream()
        try await monitor.registerProcess(id: "a") { _, status in
            continuation.yield(status.exitCode)
            throw Failure()
        }
        try await monitor.registerProcess(id: "b") { _, status in
            continuation.yield(status.exitCode)
            continuation.finish()
        }
        try await monitor.track(id: "a") { ExitStatus(exitCode: 3) }
        var received = codes.makeAsyncIterator()
        #expect(await received.next() == 3)
        try await Task.sleep(for: .milliseconds(50))
        // A failed wait counts as an exit too.
        try await monitor.track(id: "b") { throw Failure() }
        #expect(await received.next() == -1)
        #expect(await received.next() == nil)
    }
}
