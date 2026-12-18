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

import Testing

@testable import ContainerAPIService

struct ContainerLocksTests {
    /// Runs operations under `ContainerLocks` and records when they hold their locks.
    private actor Harness {
        private var locks = ContainerLocks()
        private var holders: [String: Int] = [:]
        private(set) var granted: [Int] = []
        private(set) var overlaps = 0

        func request(_ ids: Set<String>, after: Set<ContainerLocks.Ticket> = []) -> ContainerLocks.Ticket {
            locks.request(ids, after: after)
        }

        func wait(_ ticket: ContainerLocks.Ticket, number: Int = 0) async {
            await withCheckedContinuation { locks.wait(for: ticket, $0) }
            granted.append(number)
        }

        func release(_ ticket: ContainerLocks.Ticket) {
            locks.release(ticket)
        }

        func run(_ number: Int, ids: Set<String>) async {
            let ticket = locks.request(ids)
            await wait(ticket, number: number)
            for id in ids {
                overlaps += holders[id] == nil ? 0 : 1
                holders[id] = number
            }
            await Task.yield()
            for id in ids {
                overlaps += holders[id] == number ? 0 : 1
                holders[id] = nil
            }
            locks.release(ticket)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func grantsInOrderPerContainer() async {
        let harness = Harness()
        let first = await harness.request(["a", "shared"])
        let second = await harness.request(["b", "shared"])
        let third = await harness.request(["b"])
        let other = await harness.request(["c"])

        // Neither waits for the held locks.
        await harness.wait(first, number: 1)
        await harness.wait(other, number: 4)

        // `b` is free, but an earlier request waits for it.
        async let secondGranted: Void = harness.wait(second, number: 2)
        async let thirdGranted: Void = harness.wait(third, number: 3)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await harness.granted == [1, 4])

        await harness.release(first)
        await secondGranted
        #expect(await harness.granted == [1, 4, 2])
        await harness.release(second)
        await thirdGranted
        #expect(await harness.granted == [1, 4, 2, 3])
    }

    @Test(.timeLimit(.minutes(1)))
    func waitsForPredecessors() async {
        let harness = Harness()
        let first = await harness.request(["a"])
        _ = await harness.request(["b"])

        let ticket = await harness.request([], after: [first])
        async let granted: Void = harness.wait(ticket, number: 1)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await harness.granted == [])
        await harness.release(first)
        await granted

        // One released before the request isn't waited for.
        await harness.wait(harness.request([], after: [first]))
    }

    @Test(.timeLimit(.minutes(1)))
    func overlappingRequestsNeitherOverlapNorDeadlock() async {
        let harness = Harness()
        let names = ["a", "b", "c", "d", "e"]
        await withTaskGroup(of: Void.self) { group in
            for number in 1...500 {
                let ids = Set((0..<Int.random(in: 1...3)).compactMap { _ in names.randomElement() })
                group.addTask { await harness.run(number, ids: ids) }
            }
        }
        #expect(await harness.granted.count == 500)
        #expect(await harness.overlaps == 0)
    }
}
