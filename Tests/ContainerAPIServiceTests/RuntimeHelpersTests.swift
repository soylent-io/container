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

import ContainerizationError
import Testing

@testable import ContainerAPIService

struct RuntimeHelpersTests {
    /// As `bootout` reports success, or that there is no such job.
    @Test(arguments: [0, 3] as [Int32])
    func onlyAJobThatStaysIsAFailure(status: Int32) throws {
        try RuntimeHelpers.checkRemoved("job", status: status, isRegistered: false)
        #expect(throws: ContainerizationError.self) {
            try RuntimeHelpers.checkRemoved("job", status: status, isRegistered: true)
        }
    }
}
