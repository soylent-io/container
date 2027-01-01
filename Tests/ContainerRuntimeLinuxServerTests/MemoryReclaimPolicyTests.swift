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
    // A 1 GiB VM: headroom 1/16 = 64 MiB, steps of at most 256 MiB.
    let size = 1024 * mib
    let policy = MemoryReclaimPolicy(sampleInterval: .seconds(10), idleWindow: .seconds(30))

    var mib: UInt64 { Self.mib }

    func memory(target: UInt64? = nil, ceiling: UInt64? = nil) -> MemoryReclaimPolicy.Memory {
        .init(size: size, ceiling: ceiling ?? size, target: target ?? ceiling ?? size)
    }

    /// A quiet sample at `seconds`, with the balloon at what `target` asks for.
    func sample(
        _ seconds: Int64, cpuUsec: UInt64 = 0, anon: UInt64 = 100 << 20, refaults: UInt64 = 0, available: UInt64 = 800 << 20,
        target: UInt64? = nil, size: UInt64 = 1024 << 20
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
        // 800 MiB available minus 64 MiB headroom is more than a step: take 256 MiB.
        guard case .set(let first, _) = idle(until: 30, &state) else {
            Issue.record("expected a shrink after the idle window")
            return
        }
        #expect(first == size - 256 * mib)

        // The balloon took it. With less than a step to spare, the next step takes it all, down to the headroom.
        let available: UInt64 = 300 * mib
        let decision = policy.step(&state, sample: sample(40, available: available, target: first), execSessions: 0, memory: memory(target: first))
        let headroom = policy.headroom(ceiling: size)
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

    /// Quiet samples of a guest that uses `used` MiB it can't give up, each applied at once, and the last target.
    func settle(used: UInt64, size: UInt64, from start: UInt64? = nil, _ state: inout MemoryReclaimPolicy.State, seconds: Range<Int64> = 0..<200) -> UInt64 {
        var target = start ?? size
        for t in stride(from: seconds.lowerBound, to: seconds.upperBound, by: 10) {
            let sample = sample(t, available: target - min(target, used * mib), target: target, size: size)
            let decision = policy.step(&state, sample: sample, execSessions: 0, memory: .init(size: size, ceiling: size, target: target))
            target = decision.target ?? target
        }
        return target
    }

    @Test func dropsColdFileCacheWhileIdle() {
        func sample(_ seconds: Int64, cache: UInt64 = 300, cpuUsec: UInt64 = 0) -> MemoryReclaimPolicy.Sample {
            var sample = self.sample(seconds, cpuUsec: cpuUsec)
            sample.containers["c"]!.inactiveFileBytes = cache * mib
            sample.containers["small"] = .init(cpuUsageUsec: 0, refaults: 0, inactiveFileBytes: 15 * mib)
            return sample
        }
        var state = MemoryReclaimPolicy.State()
        for t in stride(from: Int64(0), through: 20, by: 10) {
            #expect(policy.cacheToDrop(&state, sample: sample(t), execSessions: 0, size: size).isEmpty)
        }
        #expect(policy.cacheToDrop(&state, sample: sample(30), execSessions: 0, size: size) == ["c": 256 * mib])
        #expect(policy.cacheToDrop(&state, sample: sample(40, cache: 200), execSessions: 0, size: size) == ["c": 44 * mib])
        // Not again before another idle window.
        #expect(policy.cacheToDrop(&state, sample: sample(50), execSessions: 0, size: size).isEmpty)
        // The container uses most of it again after the first step.
        state = .init()
        for t in stride(from: Int64(0), through: 30, by: 10) {
            _ = policy.cacheToDrop(&state, sample: sample(t, cache: 900), execSessions: 0, size: size)
        }
        #expect(policy.cacheToDrop(&state, sample: sample(40, cache: 100), execSessions: 0, size: size) == ["c": 100 * mib])
        #expect(policy.cacheToDrop(&state, sample: sample(50, cache: 900), execSessions: 0, size: size).isEmpty)
        // Activity in the middle of dropping ends it.
        state = .init()
        for t in stride(from: Int64(0), through: 20, by: 10) {
            _ = policy.cacheToDrop(&state, sample: sample(t), execSessions: 0, size: size)
        }
        #expect(!policy.cacheToDrop(&state, sample: sample(30), execSessions: 0, size: size).isEmpty)
        // Any activity starts the idle window over.
        #expect(policy.cacheToDrop(&state, sample: sample(80, cpuUsec: 5_000_000), execSessions: 0, size: size).isEmpty)
        #expect(policy.cacheToDrop(&state, sample: sample(90, cpuUsec: 5_000_000), execSessions: 0, size: size).isEmpty)
        #expect(policy.cacheToDrop(&state, sample: sample(120, cpuUsec: 5_000_000), execSessions: 1, size: size).isEmpty)
    }

    @Test func settlesAtMeasuredUsePlusHeadroom() {
        // The VM of an idle 1 GiB container has 1152 MiB. 108 and 237 MiB are estimates of what its guest
        // can't give up, without and with the free memory the kernel reserves for huge pages.
        var state = MemoryReclaimPolicy.State()
        #expect(settle(used: 108, size: 1152 * mib, &state) == (108 + 72) * mib)
        state = .init()
        #expect(settle(used: 237, size: 1152 * mib, &state) == (237 + 72) * mib)
        // The minimum headroom, and a larger VM's.
        state = .init()
        #expect(settle(used: 100, size: 640 * mib, &state) == (100 + 64) * mib)
        state = .init()
        #expect(settle(used: 200, size: 8320 * mib, &state) == (200 + 520) * mib)
    }

    @Test func followsSlowGrowthWhileIdle() {
        var state = MemoryReclaimPolicy.State()
        let size = 1152 * mib
        var target = settle(used: 108, size: size, &state)
        // Too little growth to act on, then enough: the headroom is restored without leaving idle.
        #expect(settle(used: 120, size: size, from: target, &state, seconds: 200..<210) == target)
        target = settle(used: 130, size: size, from: target, &state, seconds: 210..<220)
        #expect(target == (130 + 72) * mib)
        #expect(state.idleSince != nil)
        // A burst that takes over half the headroom is pressure.
        #expect(settle(used: 170, size: size, from: target, &state, seconds: 220..<230) == size)
        #expect(state.idleSince == nil)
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
        let low = sample(10, available: 31 * mib, target: shrunk)
        #expect(policy.step(&state, sample: low, execSessions: 0, memory: memory(target: shrunk)).target == size)
    }

    @Test func toleratesSmallDipsBelowTheHeadroom() {
        // After shrinking, MemAvailable sits near the headroom; a dip under it is not pressure.
        let shrunk = 512 * mib
        let headroom = policy.headroom(ceiling: size)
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

    @Test func startsOverAfterAGap() {
        // A busy VM paused for an hour: its CPU time over the gap looks idle.
        var state = MemoryReclaimPolicy.State(previous: sample(0))
        #expect(policy.step(&state, sample: sample(3600, cpuUsec: 5_000_000), execSessions: 0, memory: memory()) == .keep)
        #expect(state.idleSince == nil)
    }

    @Test func raisesATargetTheGuestCannotReach() {
        // The balloon should hold 512 MiB, but gave back half, and the guest uses 600 MiB.
        let shrunk = 512 * mib
        var state = MemoryReclaimPolicy.State(previous: sample(0, target: shrunk), idleSince: .seconds(0))
        var stuck = sample(30, available: 168 * mib, target: shrunk)
        stuck.balloonBytes = 256 * mib
        #expect(policy.step(&state, sample: stuck, execSessions: 0, memory: memory(target: shrunk)).target == (600 + 64) * mib)
    }

    @Test func scalesTheHeadroomWithALoweredCeiling() {
        // Started with 64 GiB, then limited to about 1 GiB: 600 MiB available isn't pressure.
        let limited = MemoryReclaimPolicy.Memory(size: 65536 * mib, ceiling: 1152 * mib, target: 1152 * mib)
        var state = MemoryReclaimPolicy.State(previous: sample(0), idleSince: .seconds(0))
        let idle = sample(30, available: 600 * mib, target: 1152 * mib, size: 65536 * mib)
        #expect(policy.step(&state, sample: idle, execSessions: 0, memory: limited).target == 864 * mib)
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
        #expect(last.target == ceiling - ceiling / 4)

        // A target above a lowered ceiling comes down to it.
        state = .init()
        #expect(policy.step(&state, sample: sample(0), execSessions: 0, memory: memory(target: size, ceiling: ceiling)).target == ceiling)

        // Even by less than the slack, while idle.
        state = .init(previous: sample(0, target: size), idleSince: .seconds(0))
        let slightlyLower = size - mib
        #expect(
            policy.step(&state, sample: sample(30, available: 64 * mib, target: size), execSessions: 0, memory: memory(target: size, ceiling: slightlyLower))
                .target == slightlyLower)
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
