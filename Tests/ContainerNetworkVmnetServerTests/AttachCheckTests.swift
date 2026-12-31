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
import Testing
import vmnet

@testable import ContainerNetworkVmnetServer

struct AttachCheckTests {
    /// Interfaces whose starts and stops are answered by the test.
    private final class FakeInterfaces: Sendable {
        struct State {
            var starts: [AttachCheck.Completion] = []
            var stops: [AttachCheck.Completion] = []
        }
        let state = Mutex(State())
        let startStatus: vmnet_return_t?
        let holdStops: Bool

        /// Answers starts with `startStatus`, or leaves them to the test if it is `nil`.
        init(startStatus: vmnet_return_t? = nil, holdStops: Bool = false) {
            self.startStatus = startStatus
            self.holdStops = holdStops
        }

        var starts: Int { state.withLock { $0.starts.count } }
        var stops: Int { state.withLock { $0.stops.count } }

        func start(_ started: @escaping AttachCheck.Completion) -> AttachCheck.Stop? {
            state.withLock { $0.starts.append(started) }
            if let startStatus { started(startStatus) }
            return { stopped in
                self.state.withLock { $0.stops.append(stopped) }
                if !self.holdStops { stopped(.VMNET_SUCCESS) }
                return .VMNET_SUCCESS
            }
        }
    }

    private static let short: Duration = .milliseconds(100)
    private static let long: Duration = .seconds(30)

    private func check(_ interfaces: FakeInterfaces, timeout: Duration = long) -> AttachCheck {
        AttachCheck(timeout: timeout, log: Logger(label: "test")) { interfaces.start($0) }
    }

    private func until(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func startsAndStopsAnInterface() async {
        let interfaces = FakeInterfaces(startStatus: .VMNET_SUCCESS)
        let check = check(interfaces)
        #expect(await check.run() == .VMNET_SUCCESS)
        #expect(await check.run() == .VMNET_SUCCESS)
        #expect(await check.close(timeout: Self.long))
        #expect(interfaces.starts == 2)
        #expect(interfaces.stops == 2)
    }

    @Test func returnsAFailedStart() async {
        let interfaces = FakeInterfaces(startStatus: .VMNET_FAILURE)
        let check = check(interfaces)
        #expect(await check.run() == .VMNET_FAILURE)
        #expect(await check.close(timeout: Self.long))
        #expect(interfaces.stops == 0)
    }

    @Test func returnsARefusedStart() async {
        let check = AttachCheck(timeout: Self.long, log: Logger(label: "test")) { _ in nil }
        #expect(await check.run() == .VMNET_FAILURE)
    }

    @Test(.timeLimit(.minutes(1)))
    func sharesARunningCheck() async throws {
        let interfaces = FakeInterfaces()
        let check = check(interfaces)
        try await withThrowingTaskGroup(of: vmnet_return_t?.self) { group in
            for _ in 0..<5 { group.addTask { await check.run() } }
            try await until { interfaces.starts == 1 }
            try await Task.sleep(for: Self.short)
            interfaces.state.withLock { $0.starts[0] }(.VMNET_SUCCESS)
            for try await status in group { #expect(status == .VMNET_SUCCESS) }
        }
        #expect(interfaces.starts == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func stopsALateInterfaceAndSkipsChecksThatTimedOut() async throws {
        let interfaces = FakeInterfaces()
        let check = check(interfaces, timeout: Self.short)
        for _ in 0..<3 { #expect(await check.run() == nil) }
        #expect(interfaces.starts == 1)
        #expect(interfaces.stops == 0)

        interfaces.state.withLock { $0.starts[0] }(.VMNET_SUCCESS)
        #expect(await check.close(timeout: Self.long))
        #expect(interfaces.starts == 1)
        #expect(interfaces.stops == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func closeWaitsUntilTheInterfaceHasStopped() async throws {
        let interfaces = FakeInterfaces(startStatus: .VMNET_SUCCESS, holdStops: true)
        let check = check(interfaces)
        #expect(await check.run() == .VMNET_SUCCESS)
        #expect(await !check.close(timeout: Self.short))
        try await until { interfaces.stops == 1 }
        interfaces.state.withLock { $0.stops[0] }(.VMNET_SUCCESS)
        #expect(await check.close(timeout: Self.long))
    }

    @Test func startsNothingAfterClose() async {
        let interfaces = FakeInterfaces(startStatus: .VMNET_SUCCESS)
        let check = check(interfaces)
        #expect(await check.close(timeout: Self.long))
        #expect(await check.run() == .VMNET_FAILURE)
        #expect(interfaces.starts == 0)
    }
}
