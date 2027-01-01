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

/// Decides the memory balloon target for idle memory reclaim. Free of I/O: the runtime samples the VM
/// and applies the decisions.
///
/// The target is the memory the guest may keep. While the VM is idle, the target moves down toward
/// a floor, in steps: what the guest can't give up, plus a headroom. Any sign of activity, or a missing
/// sample, moves it back to the ceiling at once.
struct MemoryReclaimPolicy: Sendable, Equatable {
    /// How often the runtime samples the VM.
    var sampleInterval: Duration = .seconds(10)
    /// How long the VM must stay idle before the target moves down.
    var idleWindow: Duration = .seconds(300)
    /// CPU use, as a fraction of one core, below which the VM is idle.
    var idleCPU: Double = 0.02
    /// The largest step down, as a fraction of the most the guest may have.
    var maxStepFraction: Double = 0.25
    /// Memory the guest keeps available: `headroomFraction` of the most it may have, at least `minHeadroom`. A burst up to
    /// this size between two samples fits without waiting for the balloon to deflate. It also holds the
    /// page cache that the containers and the guest agent run from.
    var minHeadroom: UInt64 = 64 << 20
    var headroomFraction: Double = 1.0 / 16
    /// The target follows the floor only when they differ by at least this fraction of the headroom, since
    /// MemAvailable fluctuates. So an idle guest keeps at least the rest of the headroom.
    var slackFraction: Double = 0.25
    /// Refaults per sample above which the VM is busy. A few are expected after shrinking evicts cache.
    var maxIdleRefaults: UInt64 = 256

    /// Samples further apart aren't compared: the VM was paused, or the sampling stuck.
    var maxSampleGap: Duration { max(sampleInterval * 3, .seconds(30)) }

    /// A container's cumulative counters.
    struct Counters: Sendable, Equatable {
        /// CPU time used.
        var cpuUsageUsec: UInt64
        /// Working set refaults, anonymous and file.
        var refaults: UInt64
    }

    /// A reading of the VM.
    struct Sample: Sendable, Equatable {
        /// When it was taken, on a monotonic clock.
        var time: Duration
        /// Each container's counters, by ID.
        var containers: [String: Counters]
        /// The containers' anonymous memory, summed. Only logged.
        var anonBytes: UInt64
        /// The guest's MemAvailable.
        var memAvailableBytes: UInt64
        /// Memory the guest's balloon holds.
        var balloonBytes: UInt64
    }

    /// The VM's memory, in bytes.
    struct Memory: Sendable, Equatable {
        /// The configured size.
        var size: UInt64
        /// The most the target may be: `size`, or less after a memory limit change.
        var ceiling: UInt64
        /// The current target.
        var target: UInt64
    }

    /// What the policy remembers between samples.
    struct State: Sendable, Equatable {
        var previous: Sample?
        /// When the VM became idle, or `nil` while it's busy.
        var idleSince: Duration?
    }

    enum Decision: Sendable, Equatable {
        case keep
        case set(target: UInt64, reason: String)
    }

    private static let mib: UInt64 = 1 << 20

    func headroom(_ memory: Memory) -> UInt64 {
        max(minHeadroom, UInt64(Double(memory.ceiling) * headroomFraction))
    }

    /// The decision for `sample`, or for a failed sample if `nil`. `execSessions` counts the exec
    /// sessions running in the VM.
    func step(_ state: inout State, sample: Sample?, execSessions: Int, memory: Memory) -> Decision {
        let previous = state.previous
        state.previous = sample
        guard let sample else {
            return busy(&state, memory: memory, reason: "no sample")
        }
        let headroom = headroom(memory)
        if execSessions > 0 {
            return busy(&state, memory: memory, reason: "\(execSessions) exec sessions running")
        }
        // Shrinking leaves the headroom available; only a dip well below it counts as pressure.
        if sample.memAvailableBytes < headroom / 2 {
            return busy(&state, memory: memory, reason: "MemAvailable \(sample.memAvailableBytes) is below half the headroom \(headroom)")
        }
        guard let previous, let activity = activity(from: previous, to: sample) else {
            // Nothing to compare with yet.
            state.idleSince = nil
            return clamp(memory)
        }
        if activity.cpu >= idleCPU {
            return busy(&state, memory: memory, reason: "CPU at \(Int(activity.cpu * 100))% of a core")
        }
        if activity.refaults > maxIdleRefaults {
            return busy(&state, memory: memory, reason: "\(activity.refaults) refaults")
        }

        let idleSince = state.idleSince ?? previous.time
        state.idleSince = idleSince
        guard sample.time - idleSince >= idleWindow else {
            return clamp(memory)
        }
        guard memory.target <= memory.ceiling else {
            return clamp(memory)
        }

        // What the guest can't give up: its kernel, agent and containers, measured rather than assumed.
        let used = memory.size - min(memory.size, sample.memAvailableBytes + sample.balloonBytes)
        let floor = roundUp(used + headroom)
        let maxStep = roundUp(UInt64(Double(memory.ceiling) * maxStepFraction))
        // Don't go lower before the balloon reached the last target. The guest may be unable to, so still go up.
        let reached = sample.balloonBytes >= memory.size - min(memory.size, memory.target)
        let lowest = reached ? memory.target - min(memory.target, maxStep) : memory.target
        let target = min(max(floor, lowest), memory.ceiling)
        let change = max(target, memory.target) - min(target, memory.target)
        guard change > 0, Double(change) >= Double(headroom) * slackFraction else {
            return .keep
        }
        let why = target < memory.target ? "idle" : "below the floor"
        return .set(
            target: target,
            reason: "\(why): MemAvailable \(sample.memAvailableBytes), anon \(sample.anonBytes), used \(used), floor \(floor)"
        )
    }

    /// CPU use, as a fraction of one core, and refaults between two samples. `nil` if they can't be compared.
    private func activity(from previous: Sample, to sample: Sample) -> (cpu: Double, refaults: UInt64)? {
        guard sample.time > previous.time, sample.time - previous.time <= maxSampleGap else {
            return nil
        }
        // Compare only containers in both samples: one that joined or left the pod isn't activity.
        var cpuUsec: UInt64 = 0
        var refaults: UInt64 = 0
        for (id, now) in sample.containers {
            guard let before = previous.containers[id] else { continue }
            cpuUsec += now.cpuUsageUsec - min(now.cpuUsageUsec, before.cpuUsageUsec)
            refaults += now.refaults - min(now.refaults, before.refaults)
        }
        return (Double(cpuUsec) / ((sample.time - previous.time) / .microseconds(1)), refaults)
    }

    /// Ends an idle period and moves the target back to the ceiling.
    private func busy(_ state: inout State, memory: Memory, reason: String) -> Decision {
        state.idleSince = nil
        guard memory.target != memory.ceiling else {
            return .keep
        }
        return .set(target: memory.ceiling, reason: reason)
    }

    /// Moves a target above the ceiling down to it.
    private func clamp(_ memory: Memory) -> Decision {
        memory.target > memory.ceiling ? .set(target: memory.ceiling, reason: "above the ceiling") : .keep
    }

    private func roundUp(_ bytes: UInt64) -> UInt64 {
        (bytes + Self.mib - 1) / Self.mib * Self.mib
    }
}
