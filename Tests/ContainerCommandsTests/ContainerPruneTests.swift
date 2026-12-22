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
import Logging
import Testing

@testable import ContainerCommands

struct ContainerPruneTests {
    @Test
    func skipsContainersThatWereNotDeleted() async {
        let result = await Application.ContainerPrune.prune(["a", "started", "broken", "b"], log: Logger(label: "test")) { _ in
            10
        } delete: { id in
            switch id {
            case "started": throw ContainerizationError(.invalidState, message: "container started is running and can not be deleted")
            case "broken": throw ContainerizationError(.internalError, message: "broken")
            default: break
            }
        }
        #expect(result.ids == ["a", "b"])
        #expect(result.size == 20)
    }
}
