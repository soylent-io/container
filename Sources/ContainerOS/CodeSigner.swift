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

import Foundation
import Security

/// Who signed a process. macOS lets a VM join a vmnet network only if both processes have the same signer.
public enum CodeSigner: Equatable, Sendable, CustomStringConvertible {
    case apple
    case team(String)
    case adHoc
    /// Not signed, or signed without a team.
    case unknown

    /// The signer of a running process. The kernel knows it too, but not while AMFI is off.
    public init(pid: pid_t) throws {
        func check(_ status: OSStatus) throws {
            guard status == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
        }
        var code: SecCode?
        try check(SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code))
        var file: SecStaticCode?
        try check(SecCodeCopyStaticCode(code!, [], &file))
        var information: CFDictionary?
        try check(SecCodeCopySigningInformation(file!, SecCSFlags(rawValue: kSecCSSigningInformation), &information))
        self.init(information: information as? [CFString: Any] ?? [:])
    }

    init(information: [CFString: Any]) {
        let flags = SecCodeSignatureFlags(rawValue: (information[kSecCodeInfoFlags] as? NSNumber)?.uint32Value ?? 0)
        if information[kSecCodeInfoPlatformIdentifier] != nil {
            self = .apple
        } else if let team = information[kSecCodeInfoTeamIdentifier] as? String {
            self = .team(team)
        } else if flags.contains(.adhoc) {
            self = .adHoc
        } else {
            self = .unknown
        }
    }

    public var description: String {
        switch self {
        case .apple: "Apple"
        case .team(let team): "team \(team)"
        case .adHoc: "ad hoc"
        case .unknown: "no known signer"
        }
    }
}
