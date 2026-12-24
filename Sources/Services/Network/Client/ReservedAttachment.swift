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

import ContainerizationExtras

/// The addresses a container has on a network, as an argument to the network's helper:
/// `<IPv4 address>,[<IPv6 address>],<hostname>`.
public struct ReservedAttachment: Sendable, Equatable, CustomStringConvertible {
    public let hostname: String
    public let ipv4Address: IPv4Address
    public let ipv6Address: IPv6Address?

    public init(hostname: String, ipv4Address: IPv4Address, ipv6Address: IPv6Address?) {
        self.hostname = hostname
        self.ipv4Address = ipv4Address
        self.ipv6Address = ipv6Address
    }

    public init?(_ description: String) {
        let parts = description.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, let ipv4Address = try? IPv4Address(parts[0]) else {
            return nil
        }
        let ipv6Address = try? IPv6Address(parts[1])
        guard ipv6Address != nil || parts[1].isEmpty else {
            return nil
        }
        self.init(hostname: parts[2], ipv4Address: ipv4Address, ipv6Address: ipv6Address)
    }

    public var description: String {
        "\(ipv4Address),\(ipv6Address?.description ?? ""),\(hostname)"
    }
}
