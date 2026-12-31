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

import Dispatch
import Logging
import Synchronization
import vmnet

/// Checks that InternetSharing answers, by starting an interface as a VM does, and stopping it again.
///
/// The port forwarding calls and `vmnet_copy_shared_interface_list` return without asking InternetSharing.
final class AttachCheck: Sendable {
    typealias Completion = @Sendable (vmnet_return_t) -> Void
    /// Completes only if it returns success.
    typealias Stop = @Sendable (@escaping Completion) -> vmnet_return_t
    /// Starts an interface and returns how to stop it, or `nil` if vmnet refuses the call.
    typealias Start = @Sendable (@escaping Completion) -> Stop?

    private struct State {
        /// The running check, shared by the containers that attach meanwhile.
        var task: Task<vmnet_return_t?, Never>?
        /// Counts the checks that ended, so that a queued one whose time is up doesn't start an interface.
        var ended = 0
        var closed = false
    }

    private let state = Mutex(State())
    /// Serial, so that a hang blocks one thread at most.
    private let queue = DispatchQueue(label: "com.apple.container.vmnet.check")
    private let timeout: Duration
    private let log: Logger
    private let start: Start

    init(timeout: Duration, log: Logger, start: @escaping Start) {
        self.timeout = timeout
        self.log = log
        self.start = start
    }

    /// Returns what InternetSharing answered, or `nil` if it didn't within the timeout.
    func run() async -> vmnet_return_t? {
        let task = state.withLock { state in
            if let task = state.task {
                return task
            }
            let number = state.ended
            let task = Task {
                let answered = VmnetCompletion()
                queue.async { self.tryInterface(number, answered: answered) }
                let status = await answered.wait(timeout: timeout)
                self.state.withLock {
                    $0.task = nil
                    $0.ended += 1
                }
                return status
            }
            state.task = task
            return task
        }
        return await task.value
    }

    /// Starts no more interfaces, and waits until the last one has stopped. Returns `false` if that takes longer
    /// than `timeout`.
    func close(timeout: Duration) async -> Bool {
        state.withLock { $0.closed = true }
        let idle = VmnetCompletion()
        queue.async { idle.complete(.VMNET_SUCCESS) }
        return await idle.wait(timeout: timeout) != nil
    }

    /// Blocks until InternetSharing has answered, also after the timeout, so that a late interface is stopped too.
    private func tryInterface(_ number: Int, answered: VmnetCompletion) {
        guard state.withLock({ !$0.closed && $0.ended == number }) else {
            answered.complete(.VMNET_FAILURE)
            return
        }
        let started = Reply()
        let stop = start { status in
            answered.complete(status)
            started.set(status)
        }
        guard let stop else {
            answered.complete(.VMNET_FAILURE)
            return
        }
        guard started.wait() == .VMNET_SUCCESS else {
            return
        }
        let stopped = Reply()
        var status = stop { stopped.set($0) }
        if status == .VMNET_SUCCESS {
            status = stopped.wait()
        }
        if status != .VMNET_SUCCESS {
            log.error("check interface failed to stop", metadata: ["status": "\(status)"])
        }
    }

    /// A status that a thread blocks for.
    private final class Reply: Sendable {
        private let status = Mutex(vmnet_return_t.VMNET_FAILURE)
        private let ready = DispatchSemaphore(value: 0)

        func set(_ value: vmnet_return_t) {
            status.withLock { $0 = value }
            ready.signal()
        }

        func wait() -> vmnet_return_t {
            ready.wait()
            return status.withLock { $0 }
        }
    }
}
