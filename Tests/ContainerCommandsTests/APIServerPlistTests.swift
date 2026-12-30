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

import ContainerPlugin
import Foundation
import Testing

@testable import ContainerCommands

struct APIServerPlistTests {
    private static func decode(_ plist: LaunchPlist) throws -> [String: Any] {
        try #require(try PropertyListSerialization.propertyList(from: plist.encode(), format: nil) as? [String: Any])
    }

    /// With `SuccessfulExit`, launchd would also start a server again and again that fails to start.
    @Test
    func startsAgainOnlyAfterCrash() throws {
        let plist = try Self.decode(Application.SystemStart.apiServerPlist(arguments: ["/bin/container-apiserver", "start"], environment: ["A": "b"]))
        #expect(plist["KeepAlive"] as? [String: Bool] == ["Crashed": true])
        #expect(plist["Label"] as? String == "com.apple.container.apiserver")
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect(plist["MachServices"] as? [String: Bool] == ["com.apple.container.apiserver": true])
        #expect(plist["ProgramArguments"] as? [String] == ["/bin/container-apiserver", "start"])
        #expect(plist["EnvironmentVariables"] as? [String: String] == ["A": "b"])
    }

    /// As for the plugins' helpers.
    @Test
    func isNotKeptAliveByDefault() throws {
        #expect(try Self.decode(LaunchPlist(label: "a", arguments: []))["KeepAlive"] == nil)
        #expect(try Self.decode(LaunchPlist(label: "a", arguments: [], keepAlive: .always))["KeepAlive"] as? Bool == true)
    }
}
