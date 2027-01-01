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

import ContainerXPC
import ContainerizationError
import Darwin
import Testing

@testable import ContainerAPIClient

struct ClientProcessTests {
    @Test
    func waitIsRetriedWhenTheConnectionBreaks() async throws {
        var attempts = 0
        let code = try await ClientProcessImpl.retryingInterrupted {
            attempts += 1
            guard attempts > 2 else {
                throw ContainerizationError(.interrupted, message: "crashed")
            }
            return 7
        }
        #expect(code == 7)
        #expect(attempts == 3)
    }

    @Test(arguments: [(ContainerizationError.Code.interrupted, 3), (.notFound, 1)])
    func waitGivesUp(code: ContainerizationError.Code, expected: Int) async {
        var attempts = 0
        await #expect(throws: ContainerizationError.self) {
            try await ClientProcessImpl.retryingInterrupted(limit: 2) {
                attempts += 1
                throw ContainerizationError(code, message: "failed")
            }
        }
        #expect(attempts == expected)
    }

    @Test
    func longWaitsAreRetriedWithoutLimit() async throws {
        var attempts = 0
        try await ClientProcessImpl.retryingInterrupted(limit: 1, reset: .zero) {
            attempts += 1
            guard attempts > 5 else {
                throw ContainerizationError(.interrupted, message: "crashed")
            }
        }
        #expect(attempts == 6)
    }

    @Test
    func killRequestEncodesSignalAsString() throws {
        let process = ClientProcessImpl(
            containerId: "container-id", processId: "process-id", instance: "instance", xpcClient: XPCClient(service: "test"))
        let request = try process.killRequest(SIGUSR1)

        #expect(request.string(key: XPCMessage.routeKey) == XPCRoute.containerKill.rawValue)
        #expect(request.string(key: .id) == "container-id")
        #expect(request.string(key: .processIdentifier) == "process-id")
        #expect(request.string(key: .containerInstance) == "instance")
        #expect(request.string(key: .signal) == "USR1")
    }

    @Test
    func forwardedSignalsUseLinuxCompatibleNames() throws {
        #expect(try ClientProcessImpl.forwardedSignalName(SIGINT) == "INT")
        #expect(try ClientProcessImpl.forwardedSignalName(SIGKILL) == "KILL")
        #expect(try ClientProcessImpl.forwardedSignalName(SIGTERM) == "TERM")
        #expect(try ClientProcessImpl.forwardedSignalName(SIGWINCH) == "WINCH")
        #expect(try ClientProcessImpl.forwardedSignalName(SIGUSR1) == "USR1")
        #expect(try ClientProcessImpl.forwardedSignalName(SIGUSR2) == "USR2")
    }

    @Test
    func forwardedSignalFallsBackToNumberForRealTimeSignals() throws {
        #expect(try ClientProcessImpl.forwardedSignalName(34) == "34")
        #expect(try ClientProcessImpl.forwardedSignalName(64) == "64")
    }

    @Test
    func forwardedSignalRejectsUnsupportedSignal() {
        #expect(throws: Error.self) {
            try ClientProcessImpl.forwardedSignalName(Int32.max)
        }
    }

    @Test
    func forwardedSignalRejectsHostOnlySignal() {
        #expect {
            try ClientProcessImpl.forwardedSignalName(SIGINFO)
        } throws: { error in
            guard let error = error as? ContainerizationError else {
                return false
            }
            return error.code == .invalidArgument
        }
    }
}
