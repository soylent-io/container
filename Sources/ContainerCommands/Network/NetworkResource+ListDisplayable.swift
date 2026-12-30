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

extension NetworkResource: ListDisplayable {
    public static var tableHeader: [String] {
        ["NETWORK", "SUBNET"]
    }

    public var tableRow: [String] {
        if startError == nil {
            return [id, status.ipv4Subnet.description]
        }
        return [id, configuration.ipv4Subnet.map { "\($0) (not running)" } ?? "(not running)"]
    }

    public var quietValue: String {
        id
    }
}
