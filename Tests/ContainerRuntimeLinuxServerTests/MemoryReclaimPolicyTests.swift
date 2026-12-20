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
import Testing

@testable import ContainerRuntimeLinuxServer

struct MemoryReclaimPolicyTests {
    static let mib: UInt64 = 1 << 20
    // A 1 GiB VM: 128 MiB overhead, headroom 10% = 102.4 MiB, steps of at most 256 MiB.
    let size = 1024 * mib
    let policy = MemoryReclaimPolicy(sampleInterval: .seconds(10), idleWindow: .seconds(30))

    var mib: UInt64 { Self.mib }

    func memory(target: UInt64? = nil, ceiling: UInt64? = nil) -> MemoryReclaimPolicy.Memory {
        .init(size: size, ceiling: ceiling ?? size, target: target ?? ceiling ?? size)
    }

    /// A quiet sample at `seconds`, with the balloon at what `target` asks for.
    func sample(
        _ seconds: Int64, cpuUsec: UInt64 = 0, anon: UInt64 = 100 << 20, refaults: UInt64 = 0, available: UInt64 = 800 << 20,
        target: UInt64? = nil
    ) -> MemoryReclaimPolicy.Sample {
        .init(
            time: .seconds(seconds), containers: ["c": .init(cpuUsageUsec: cpuUsec, refaults: refaults)], anonBytes: anon,
            memAvailableBytes: available, balloonBytes: size - (target ?? size))
    }

    /// Runs quiet samples every 10 s from 0 to `seconds`, at the full target.
    func idle(until seconds: Int64, _ state: inout MemoryReclaimPolicy.State) -> MemoryReclaimPolicy.Decision {
        var decision = MemoryReclaimPolicy.Decision.keep
        for t in stride(from: Int64(0), through: seconds, by: 10) {
            decision = policy.step(&state, sample: sample(t), execSessions: 0, memory: memory())
        }
        return decision
    }

    @Test func waitsForTheIdleWindow() {
        var state = MemoryReclaimPolicy.State()
        #expect(idle(until: 20, &state) == .keep)
        #expect(state.idleSince == .seconds(0))
    }

    @Test func shrinksInStepsWhileIdle() throws {
        var state = MemoryReclaimPolicy.State()
        // 800 MiB available minus ~102 MiB headroom is more than a step: take 256 MiB.
        guard case .set(let first, _) = idle(until: 30, &state) else {
            Issue.record("expected a shrink after the idle window")
            return
        }
        #expect(first == size - 256 * mib)

        // The balloon took it. With less than a step to spare, the next step takes it all, down to the headroom.
        let available: UInt64 = 300 * mib
        let decision = policy.step(&state, sample: sample(40, available: available, target: first), execSessions: 0, memory: memory(target: first))
        let headroom = policy.headroom(memory())
        guard case .set(let second, _) = decision else {
            Issue.record("expected a second shrink, got \(decision)")
            return
        }
        #expect(second == (first - (available - headroom) + mib - 1) / mib * mib)
        #expect(first - second <= 256 * mib)
    }

    @Test func waitsForTheBalloonToCatchUp() {
        var state = MemoryReclaimPolicy.State()
        guard case .set(let first, _) = idle(until: 30, &state) else {
            Issue.record("expected a shrink")
            return
        }
        // The balloon holds only half of what it was asked to take.
        var lagging = sample(40, target: first)
        lagging.balloonBytes /= 2
        #expect(policy.step(&state, sample: lagging, execSessions: 0, memory: memory(target: first)) == .keep)
    }

    @Test func neverShrinksBelowTheFloor() {
        var state = MemoryReclaimPolicy.State()
        let anon: UInt64 = 600 * mib
        let headroom = policy.headroom(memory())
        let floor = (policy.guestOverhead + anon + headroom + mib - 1) / mib * mib
        var decision = MemoryReclaimPolicy.Decision.keep
        for t in stride(from: Int64(0), through: 30, by: 10) {
            decision = policy.step(&state, sample: sample(t, anon: anon), execSessions: 0, memory: memory())
        }
        #expect(decision.target == max(floor, size - 256 * mib))
        // Close to the floor, the next step stops at it.
        let target = floor + 10 * mib
        decision = policy.step(&state, sample: sample(40, anon: anon, target: target), execSessions: 0, memory: memory(target: target))
        #expect(decision.target == floor)
        #expect(policy.step(&state, sample: sample(50, anon: anon, target: floor), execSessions: 0, memory: memory(target: floor)) == .keep)
    }

    @Test func growsAtOnceWhenBusy() {
        let shrunk = 512 * mib
        // 10 s of CPU at 5% of a core.
        var state = MemoryReclaimPolicy.State(previous: sample(0, target: shrunk), idleSince: .seconds(0))
        let busy = sample(10, cpuUsec: 500_000, target: shrunk)
        #expect(policy.step(&state, sample: busy, execSessions: 0, memory: memory(target: shrunk)).target == size)
        #expect(state.idleSince == nil)

        // Light CPU, below the threshold, stays idle.
        state = .init(previous: sample(0, target: shrunk), idleSince: .seconds(0))
        let light = sample(10, cpuUsec: 100_000, target: shrunk)
        #expect(policy.step(&state, sample: light, execSessions: 0, memory: memory(target: shrunk)).target != size)
    }

    @Test func growsWhenAnExecStarts() {
        let shrunk = 512 * mib
        var state = MemoryReclaimPolicy.State(previous: sample(0, target: shrunk), idleSince: .seconds(0))
        #expect(policy.step(&state, sample: sample(10, target: shrunk), execSessions: 1, memory: memory(target: shrunk)).target == size)
        #expect(state.idleSince == nil)
    }

    @Test func growsWhenLowOnMemory() {
        let shrunk = 512 * mib
        var state = MemoryReclaimPolicy.State(previous: sample(0, target: shrunk), idleSince: .seconds(0))
        let low = sample(10, available: 32 * mib, target: shrunk)
        #expect(policy.step(&state, sample: low, execSessions: 0, memory: memory(target: shrunk)).target == size)
    }

    @Test func toleratesSmallDipsBelowTheHeadroom() {
        // After shrinking, MemAvailable sits near the headroom; a dip under it is not pressure.
        let shrunk = 512 * mib
        let headroom = policy.headroom(memory())
        var state = MemoryReclaimPolicy.State(previous: sample(0, target: shrunk), idleSince: .seconds(0))
        let dip = sample(10, available: headroom - 4 * mib, target: shrunk)
        #expect(policy.step(&state, sample: dip, execSessions: 0, memory: memory(target: shrunk)) == .keep)
        #expect(state.idleSince == .seconds(0))
    }

    @Test func growsOnRefaults() {
        let shrunk = 512 * mib
        var state = MemoryReclaimPolicy.State(previous: sample(0, refaults: 10, target: shrunk), idleSince: .seconds(0))
        // A few refaults are expected after shrinking evicts cache.
        let few = sample(10, refaults: 10 + policy.maxIdleRefaults, target: shrunk)
        #expect(policy.step(&state, sample: few, execSessions: 0, memory: memory(target: shrunk)) == .keep)
        let many = sample(20, refaults: 11 + 2 * policy.maxIdleRefaults, target: shrunk)
        #expect(policy.step(&state, sample: many, execSessions: 0, memory: memory(target: shrunk)).target == size)
        #expect(state.idleSince == nil)
    }

    @Test func ignoresContainersJoiningOrLeaving() {
        let shrunk = 512 * mib
        var before = sample(0, cpuUsec: 1_000_000_000, refaults: 1_000_000, target: shrunk)
        before.containers["gone"] = .init(cpuUsageUsec: 5_000_000_000, refaults: 5_000_000)
        var state = MemoryReclaimPolicy.State(previous: before, idleSince: .seconds(0))
        var after = sample(10, cpuUsec: 1_000_000_000, refaults: 1_000_000, target: shrunk)
        after.containers["new"] = .init(cpuUsageUsec: 9_000_000_000, refaults: 9_000_000)
        #expect(policy.step(&state, sample: after, execSessions: 0, memory: memory(target: shrunk)) == .keep)
        #expect(state.idleSince == .seconds(0))
    }

    @Test func missingSampleCountsAsBusy() {
        let shrunk = 512 * mib
        var state = MemoryReclaimPolicy.State(previous: sample(0, target: shrunk), idleSince: .seconds(0))
        #expect(policy.step(&state, sample: nil, execSessions: 0, memory: memory(target: shrunk)).target == size)
        #expect(state.idleSince == nil)
        #expect(state.previous == nil)

        // At the ceiling already, nothing to do; the next sample has nothing to compare with.
        #expect(policy.step(&state, sample: nil, execSessions: 0, memory: memory()) == .keep)
        #expect(policy.step(&state, sample: sample(20), execSessions: 0, memory: memory()) == .keep)
        #expect(state.idleSince == nil)
    }

    @Test func staysWithinTheCeiling() {
        // setMemory lowered the ceiling to 768 MiB: growing stops there.
        let ceiling = 768 * mib
        let shrunk = 512 * mib
        var state = MemoryReclaimPolicy.State(previous: sample(0, target: shrunk), idleSince: .seconds(0))
        let decision = policy.step(&state, sample: sample(10, target: shrunk), execSessions: 1, memory: memory(target: shrunk, ceiling: ceiling))
        #expect(decision.target == ceiling)

        // Idle with little anon: the target moves down from the ceiling, not from the VM's size.
        state = .init()
        var last = MemoryReclaimPolicy.Decision.keep
        for t in stride(from: Int64(0), through: 30, by: 10) {
            last = policy.step(&state, sample: sample(t, target: ceiling), execSessions: 0, memory: memory(ceiling: ceiling))
        }
        #expect(last.target == ceiling - 256 * mib)

        // A target above a lowered ceiling comes down to it.
        state = .init()
        #expect(policy.step(&state, sample: sample(0), execSessions: 0, memory: memory(target: size, ceiling: ceiling)).target == ceiling)
    }
}

extension MemoryReclaimPolicy.Decision {
    var target: UInt64? {
        guard case .set(let target, _) = self else { return nil }
        return target
    }
}

struct MemoryReclaimLabelTests {
    @Test func labelsOverrideTimings() {
        let policy = RuntimeService.memoryReclaimPolicy(labels: [
            ResourceLabelKeys.memoryReclaimSampleInterval: "1",
            ResourceLabelKeys.memoryReclaimIdleWindow: "5",
        ])
        #expect(policy.sampleInterval == .seconds(1))
        #expect(policy.idleWindow == .seconds(5))
    }

    @Test func defaultsWithoutLabels() {
        #expect(RuntimeService.memoryReclaimPolicy(labels: [:]) == MemoryReclaimPolicy())
        #expect(RuntimeService.memoryReclaimPolicy(labels: [ResourceLabelKeys.memoryReclaimSampleInterval: "0"]) == MemoryReclaimPolicy())
    }
}
