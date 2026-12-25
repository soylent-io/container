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
import Testing

@testable import ContainerOS

struct CodeSignerTests {
    @Test func readsSigner() {
        #expect(CodeSigner(information: [kSecCodeInfoPlatformIdentifier: 15, kSecCodeInfoFlags: 0]) == .apple)
        #expect(CodeSigner(information: [kSecCodeInfoTeamIdentifier: "ABCDE12345", kSecCodeInfoFlags: 0x10000]) == .team("ABCDE12345"))
        #expect(CodeSigner(information: [kSecCodeInfoFlags: 0x10002]) == .adHoc)
        #expect(CodeSigner(information: [kSecCodeInfoFlags: 0]) == .unknown)
        #expect(CodeSigner(information: [:]) == .unknown)
    }

    @Test func readsSignerOfAnotherProcess() throws {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        defer {
            process.terminate()
            process.waitUntilExit()
        }
        #expect(try CodeSigner(pid: process.processIdentifier) == .apple)
    }

    @Test func failsWithoutProcess() {
        #expect(throws: NSError.self) { try CodeSigner(pid: 0x7fff_fff0) }
    }
}
