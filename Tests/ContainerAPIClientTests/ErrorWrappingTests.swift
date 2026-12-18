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

import ContainerAPIClient
import ContainerXPC
import ContainerizationError
import Foundation
import Testing

struct ErrorWrappingTests {
    @Test
    func wrappingKeepsContainerizationErrorCode() {
        let cause = ContainerizationError(.exists, message: "address in use")
        let error = ContainerizationError(wrapping: cause, message: "failed to bootstrap container")
        #expect(error.code == .exists)
        #expect(error.message == "failed to bootstrap container")
    }

    @Test
    func wrappingOtherErrorIsInternalError() {
        let error = ContainerizationError(wrapping: CocoaError(.fileNoSuchFile), message: "failed to bootstrap container")
        #expect(error.code == .internalError)
    }

    @Test
    func xpcErrorKeepsWrappedCode() {
        let cause = ContainerizationError(.unsupported, message: "cannot set IPv6 address")
        let message = XPCMessage(route: "test")
        message.set(error: ContainerizationError(wrapping: cause, message: "failed to bootstrap container"))

        do {
            try message.error()
            Issue.record("expected an error")
        } catch {
            #expect((error as? ContainerizationError)?.code == .unsupported)
        }
    }
}
