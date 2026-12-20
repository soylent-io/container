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

struct ContainersServiceHelperLabelTests {
    @Test
    func selectsInstancesOfTheService() {
        let labels = [
            "com.apple.container.apiserver",
            "com.apple.container.container-runtime-linux",
            "com.apple.container.container-runtime-linux.web",
            "com.apple.container.container-runtime-linux.my.dotted.id",
            "com.apple.container.container-runtime-linux-other.x",
            "com.apple.container.container-network-vmnet.default",
            "com.example.container-runtime-linux.y",
        ]
        let ids = ContainersService.instanceIDs(in: labels, of: "com.apple.container.container-runtime-linux")
        #expect(ids == ["web", "my.dotted.id"])
    }
}
